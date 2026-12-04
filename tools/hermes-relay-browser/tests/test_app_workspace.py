"""Regression tests for Relay app files in a non-local terminal."""

import base64
import json
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from relay_browser import apps


class GuestEnvironment:
    def __init__(self, cwd):
        self.cwd = str(cwd)

    def execute(self, command, *, cwd, stdin_data, timeout):
        args = shlex.split(command)
        proc = subprocess.run(
            [sys.executable, *args[1:]], cwd=cwd,
            input=stdin_data, capture_output=True, text=True, timeout=timeout,
        )
        return {"returncode": proc.returncode, "output": proc.stdout}


class AppWorkspaceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.guest = Path(tmp.name) / "guest"
        self.host = Path(tmp.name) / "host"
        self.guest.mkdir()
        (self.host / "weather").mkdir(parents=True)
        self.host_index = self.host / "weather/index.html"
        self.host_index.write_text("host version")
        env = GuestEnvironment(self.guest)
        ops = SimpleNamespace(env=env, cwd=str(self.host))
        modules = {
            "tools.environments.base": SimpleNamespace(env_uses_host_filesystem=lambda environment: False),
            "tools.file_tools": SimpleNamespace(_get_file_ops=lambda task_id: ops),
        }
        mock = patch.dict(sys.modules, modules)
        mock.start()
        self.addCleanup(mock.stop)
        target = patch.object(apps, "_base_and_target", return_value=(("base", "token", "owner", "dm"), None))
        target.start()
        self.addCleanup(target.stop)
        resolved = patch.object(apps, "_resolve", return_value={"id": "weather"})
        resolved.start()
        self.addCleanup(resolved.stop)

    def test_push_reads_index_and_manifest_from_guest(self):
        folder = self.guest / "weather"
        folder.mkdir()
        (folder / "index.html").write_text("guest version")
        (folder / "relay.json").write_text('{"widgets":[]}')
        response = {"app": {"name": "Weather"}, "version": {"id": "v1"}}
        with patch.object(apps, "_api", return_value=(200, response)) as api, patch.object(apps, "_report", return_value={}):
            result = json.loads(apps.relay_app_push({"app": "weather", "dir": "weather"}, task_id="relay-turn"))
        self.assertTrue(result["ok"])
        self.assertEqual(result["folder"], str(folder.resolve()))
        files = api.call_args.args[2]["files"]
        self.assertEqual(base64.b64decode(files["index.html"]), b"guest version")
        self.assertEqual(base64.b64decode(files["relay.json"]), b'{"widgets":[]}')

    def test_push_accepts_a_widget_only_guest_folder(self):
        folder = self.guest / "weather"
        folder.mkdir()
        (folder / "relay.json").write_text('{"page":false,"widgets":[{"id":"status","entry":"status.html","sizes":["s"]}]}')
        (folder / "status.html").write_text("<p>Ready</p>")
        response = {"app": {"name": "Weather"}, "version": {"id": "v1", "page": False}}
        with patch.object(apps, "_api", return_value=(200, response)) as api, patch.object(apps, "_report", return_value={}):
            result = json.loads(apps.relay_app_push({"app": "weather", "dir": "weather"}, task_id="relay-turn"))
        self.assertTrue(result["ok"])
        self.assertIs(result["page"], False)
        self.assertEqual(set(api.call_args.args[2]["files"]), {"relay.json", "status.html"})

    def test_pull_writes_to_guest_only(self):
        files = {"index.html": base64.b64encode(b"pulled").decode(), "../outside": ""}
        with patch.object(apps, "_api", return_value=(200, {"id": "v2", "files": files})):
            result = json.loads(apps.relay_app_pull({"app": "weather", "dir": "weather"}, task_id="relay-turn"))
        self.assertTrue(result["ok"])
        self.assertEqual(result["files"], ["index.html"])
        self.assertEqual((self.guest / "weather/index.html").read_bytes(), b"pulled")
        self.assertEqual(self.host_index.read_text(), "host version")
        self.assertFalse((self.guest / "outside").exists())


if __name__ == "__main__":
    unittest.main()
