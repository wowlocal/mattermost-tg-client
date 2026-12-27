"""Tests of widget-only bot apps in the relay_apps tools (docs/relay-agent-browser.md, "Widget-only apps"): relay.json
``"page": false`` needs no index.html, the push reports the app as widget-only, relay_app_open answers no_page, and
the guidance explains when to make one.

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest discover -s tests -v
The plugin's HTTP API and the phone's report are fakes.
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

from relay_browser import apps  # noqa: E402

USER, CHANNEL = "u" * 26, "c" * 26


class FakePlugin:
    """The plugin's /v1/apps API, as far as the tools use it: one app, pushes answered like widgets.go does."""

    def __init__(self, page=True):
        self.page = page
        self.app = None
        self.pushes: list[dict] = []

    def __call__(self, method, path, body=None, raw=None, timeout_s=60):
        if method == "GET" and path.startswith("?user_id="):
            return 200, {"apps": [self.app] if self.app else []}
        if method == "POST" and path == "":
            self.app = {"id": body["slug"], "slug": body["slug"], "name": body["name"], "head": "", "versions": []}
            return 201, self.app
        if method == "POST" and path.endswith("/versions"):
            self.pushes.append(body)
            files = {k: base64.b64decode(v).decode() for k, v in body["files"].items()}
            manifest = json.loads(files.get("relay.json", "{}"))
            page = manifest.get("page") is not False
            widgets = []
            for w in manifest.get("widgets", []):
                info = {"id": w["id"], "name": w.get("name", w["id"]), "sizes": w["sizes"], "default": w["sizes"][0], "open": "/"}
                if not page or w.get("opens") is False:
                    info["opens"] = False
                widgets.append(info)
            version = {"id": f"v{len(self.pushes)}", "widgets": widgets}
            if not page:
                version["page"] = False
            self.app["head"] = version["id"]
            self.app["versions"].append(version)
            return 200, {"app": self.app, "version": version}
        return 404, {"error": "not_found"}


def write(folder: Path, files: dict[str, str]) -> None:
    for name, text in files.items():
        (folder / name).write_text(text)


WIDGET_ONLY = json.dumps({"page": False, "widgets": [{"id": "status", "name": "Server", "entry": "status.html", "sizes": ["s", "m"]}]})


class WidgetOnlyAppTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.folder = Path(self.tmp.name) / "pulse"
        self.folder.mkdir()
        self.plugin = FakePlugin()
        self.report = mock.MagicMock(return_value={"open": False, "widgets": [{"id": "status", "rendered": True, "ready": "signal", "opens": False}]})
        self.command = mock.MagicMock(return_value={"ok": True})
        patches = [
            mock.patch.object(apps, "_base_and_target", return_value=(("https://mm", "token", USER, CHANNEL), None)),
            mock.patch.object(apps, "_api", self.plugin),
            mock.patch.object(apps, "_report", self.report),
            mock.patch.object(apps, "_command_result", self.command),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(self.tmp.cleanup)

    def push(self, **extra):
        out = apps.relay_app_push({"app": "pulse", "dir": str(self.folder), **extra})
        return json.loads(out if isinstance(out, str) else out["text_summary"])

    def test_a_widget_only_folder_needs_no_index_and_is_reported_as_such(self):
        write(self.folder, {"relay.json": WIDGET_ONLY, "status.html": "<p>up</p>"})
        out = self.push()
        self.assertTrue(out["ok"], out)
        self.assertEqual(sorted(self.plugin.pushes[0]["files"]), ["relay.json", "status.html"])
        self.assertIs(out["page"], False)
        self.assertIn("widget-only app", out["note"])
        self.assertEqual(out["widgets"][0]["opens"], False)
        # The phone's widget report is asked for (the widgets render whether or not anything is open).
        self.assertIs(self.report.call_args.kwargs.get("widgets"), True)

    def test_a_folder_without_index_and_without_page_false_is_refused_with_the_hint(self):
        write(self.folder, {"relay.json": json.dumps({"widgets": [{"id": "s", "entry": "s.html", "sizes": ["s"]}]}), "s.html": "<p>"})
        out = self.push()
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"], "bad_folder")
        self.assertIn('"page": false', out["detail"])
        self.assertEqual(self.plugin.pushes, [])
        # A relay.json that is not JSON keeps the page (the plugin would name the problem): still refused here.
        write(self.folder, {"relay.json": "{not json"})
        self.assertEqual(self.push()["error"], "bad_folder")

    def test_an_app_with_a_page_is_unchanged(self):
        write(self.folder, {"index.html": "<h1>app</h1>", "relay.json": json.dumps({"widgets": [{"id": "s", "entry": "s.html", "sizes": ["s"], "opens": False}]}), "s.html": "<p>"})
        out = self.push()
        self.assertTrue(out["ok"], out)
        self.assertNotIn("page", out)
        # "opens": false on one widget is passed through.
        self.assertEqual(out["widgets"][0]["opens"], False)

    def test_open_answers_no_page_without_asking_the_phone(self):
        write(self.folder, {"relay.json": WIDGET_ONLY, "status.html": "<p>up</p>"})
        self.push()
        out = json.loads(apps.relay_app_open({"app": "pulse"}))
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"], "no_page")
        self.assertIn("widget-only", out["detail"])
        self.command.assert_not_called()

    def test_list_marks_the_app_widget_only(self):
        write(self.folder, {"relay.json": WIDGET_ONLY, "status.html": "<p>up</p>"})
        self.push()
        listed = json.loads(apps.relay_app_list({}))
        self.assertIs(listed["apps"][0]["page"], False)

    def test_open_still_works_for_an_app_with_a_page(self):
        write(self.folder, {"index.html": "<h1>app</h1>"})
        self.push()
        out = json.loads(apps.relay_app_open({"app": "pulse"}))
        self.assertTrue(out["ok"])
        self.command.assert_called_once()


class GuidanceTests(unittest.TestCase):
    def test_the_push_description_explains_widget_only_apps_and_when_to_use_them(self):
        description = apps.SCHEMAS["relay_app_push"]["description"]
        for needle in ('"page": false', "needs no index.html", "opens nothing", "dashboard tile", "Make a full app",
                       '"opens": false', "no_page"):
            self.assertIn(needle, description)

    def test_the_open_description_mentions_no_page(self):
        self.assertIn("no_page", json.dumps(apps.SCHEMAS["relay_app_open"]))


if __name__ == "__main__":
    unittest.main()
