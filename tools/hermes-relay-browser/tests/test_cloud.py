"""The cloud browser (plugin 0.16.0, docs/relay-cloud-handoff.md): results say where the page runs, and the new
errors get guidance the agent can act on."""
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import relay_browser as rb  # noqa: E402


class CloudResults(unittest.TestCase):
    def test_runs_on_cloud(self):
        out = json.loads(rb._format("snapshot", {"ok": True, "observation": "URL: x", "runs_on": "cloud", "cloud_tier": "reliable"}))
        self.assertEqual(out["runs_on"], "cloud")
        self.assertIn("cloud browser", out["where"])
        self.assertIn("reliable", out["where"])

    def test_phone_says_nothing_extra(self):
        out = json.loads(rb._format("snapshot", {"ok": True, "observation": "URL: x", "runs_on": "phone"}))
        self.assertNotIn("where", out)

    def test_needs_person(self):
        out = json.loads(rb._format("eval", {"ok": False, "error": "needs_person", "outcome": "…"}))
        self.assertIn("client_browser_hand_over", out["guidance"])

    def test_back_on_phone(self):
        for code in ("cloud_full", "cloud_restarted", "refused"):
            out = json.loads(rb._format("click", {"ok": False, "error": code}))
            self.assertIn("back on the person's phone", out["guidance"])
        out = json.loads(rb._format("click", {"ok": False, "error": "interrupted", "outcome": "the page moved"}))
        self.assertIn("back on the person's phone", out["guidance"])

    def test_not_about_the_cloud(self):
        """A local stop and a phone that went to the background without the cloud get no cloud wording."""
        out = json.loads(rb._format("click", {"ok": False, "error": "interrupted", "detail": "stopped before the device answered"}))
        self.assertNotIn("cloud", out.get("guidance", ""))
        out = json.loads(rb._format("click", {"ok": False, "error": "app_backgrounded", "outcome": "Relay went to the background"}))
        self.assertIn("went to the background", out["guidance"])
        self.assertNotIn("cloud", out["guidance"])

    def test_backgrounded_with_cloud_continues(self):
        for code in ("app_backgrounded", "interrupted"):
            out = json.loads(rb._format("click", {"ok": False, "error": code, "cloud_continues": True}))
            self.assertIn("read the page again", out["guidance"])
            self.assertNotIn("end your turn", out["guidance"])

    def test_move_note_kept(self):
        note = "The page moved to the cloud and was reopened at https://x/; read it again before acting."
        out = json.loads(rb._format("snapshot", {"ok": True, "observation": "URL: x", "note": note, "runs_on": "cloud"}))
        self.assertEqual(out["note"], note)

    def test_held_waits_past_the_timeout(self):
        """A command the plugin holds while the page moves is waited for beyond the tool's own timeout."""
        from unittest import mock
        views = [(202, {"state": "held", "held": True, "id": "x"})] * 3 + [(200, {"state": "done", "result": {"ok": True, "runs_on": "cloud"}})]
        clock = {"t": 0.0}

        def fake_request(method, url, token, body=None, timeout_s=30):
            clock["t"] += 40.0          # each poll takes 40 s of the clock: three would exceed timeout + 15
            return views.pop(0)
        with mock.patch.object(rb, "_request", side_effect=fake_request), \
                mock.patch.object(rb.time, "monotonic", side_effect=lambda: clock["t"]), \
                mock.patch.object(rb, "_wait", side_effect=lambda f, label, activity: (f(), False)):
            out = rb._run_v2("http://x", "t", {"id": "x", "user_id": "u", "channel_id": "c", "action": "snapshot"}, 30, "snap")
        self.assertTrue(out.get("ok"), out)
        self.assertEqual(out.get("runs_on"), "cloud")

    def test_versions(self):
        here = os.path.join(os.path.dirname(__file__), "..")
        self.assertIn("version: 0.29.5", open(os.path.join(here, "relay_browser", "plugin.yaml")).read())
        skill = open(os.path.join(here, "skills", "relay", "SKILL.md")).read()
        self.assertIn("version: 0.12.5", skill)
        self.assertIn("cloud browser", skill)


if __name__ == "__main__":
    unittest.main()
