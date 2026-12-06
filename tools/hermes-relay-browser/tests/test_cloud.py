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
        for code in ("cloud_full", "cloud_restarted", "app_backgrounded"):
            out = json.loads(rb._format("click", {"ok": False, "error": code}))
            self.assertIn("back on the person's phone", out["guidance"])

    def test_move_note_kept(self):
        note = "The page moved to the cloud and was reopened at https://x/; read it again before acting."
        out = json.loads(rb._format("snapshot", {"ok": True, "observation": "URL: x", "note": note, "runs_on": "cloud"}))
        self.assertEqual(out["note"], note)

    def test_versions(self):
        here = os.path.join(os.path.dirname(__file__), "..")
        self.assertIn("version: 0.24.0", open(os.path.join(here, "relay_browser", "plugin.yaml")).read())
        skill = open(os.path.join(here, "skills", "relay", "SKILL.md")).read()
        self.assertIn("version: 0.8.0", skill)
        self.assertIn("cloud browser", skill)


if __name__ == "__main__":
    unittest.main()
