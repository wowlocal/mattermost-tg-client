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

    def test_login_refusal_and_unconfirmed_close(self):
        login = json.loads(rb._format("snapshot", {"ok": True, "runs_on": "phone", "cloud_fallback": "login_required"}))
        self.assertIn("sign-in screen", login["where"])
        close = json.loads(rb._format("close", {"ok": False, "error": "client_unavailable"}))
        self.assertIn("not confirmed", close["guidance"])
        self.assertIn("Do not reopen", close["guidance"])

    def test_no_early_announcement_of_ownership(self):
        value = json.loads(rb._format("take_back", {"ok": False, "error": "return_pending"}))
        self.assertIn("Do not claim it succeeded", value["guidance"])
        self.assertIn("client_browser_snapshot", value["guidance"])
        self.assertNotIn("where", value)

    def test_phone_says_nothing_extra(self):
        out = json.loads(rb._format("snapshot", {"ok": True, "observation": "URL: x", "runs_on": "phone"}))
        self.assertNotIn("where", out)

    def test_needs_person(self):
        out = json.loads(rb._format("eval", {"ok": False, "error": "needs_person", "outcome": "…"}))
        self.assertIn("client_browser_hand_over", out["guidance"])

    def test_back_on_phone(self):
        for code in ("cloud_full", "refused"):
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

    def test_no_ack_does_not_assume_the_person_closed_relay(self):
        for wake in [True, False]:
            out = json.loads(rb._format("snapshot", {"ok":False, "error":"client_unavailable", "wake_registered":wake}))
            self.assertIn("already be open", out["guidance"])
            self.assertNotIn("is not open", out["guidance"])
            self.assertEqual("wake is registered" in out["guidance"], wake)

    def test_local_owner_loss_never_prompts_another_login(self):
        for error, phase in (("app_backgrounded", "executing"), ("needs_person", "queued")):
            out = json.loads(rb._format("click", {"ok": False, "error": error, "phase": phase,
                                                  "runs_on": "phone", "device_required": True}))
            self.assertIn("Do not request another hand-over", out["guidance"])
            self.assertIn("end your turn", out["guidance"])
            self.assertNotIn("client_browser_hand_over", out["guidance"])
            self.assertIn("Never repeat" if phase == "executing" else "did not run", out["guidance"])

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
        self.assertIn("version: 0.38.2", open(os.path.join(here, "relay_browser", "plugin.yaml")).read())
        skill = open(os.path.join(here, "skills", "relay", "SKILL.md")).read()
        self.assertIn("version: 0.21.2", skill)
        self.assertIn("cloud browser", skill)




class CloudFirst(unittest.TestCase):
    """Cloud-first (plugin 0.22.0, docs/relay-cloud-first.md)."""

    def test_where_says_default(self):
        out = json.loads(rb._format("snapshot", {"ok": True, "observation": "URL: x", "runs_on": "cloud", "cloud_tier": "standard"}))
        self.assertIn("the default", out["where"])
        self.assertIn("Hand over only", out["where"])

    def test_fallback_says_phone(self):
        out = json.loads(rb._format("open", {"ok": True, "observation": "URL: x", "runs_on": "phone", "cloud_fallback": "cloud_unavailable"}))
        self.assertIn("on the person's phone", out["where"])
        self.assertIn("cloud_unavailable", out["where"])

    def test_pending_hand_over_ends_the_turn(self):
        out = json.loads(rb._format("snapshot", {"ok": False, "error": "needs_person", "handover_pending": True, "handover_id": "h1"}))
        self.assertIn("end your turn", out["guidance"])
        self.assertIn("Do not ask again", out["guidance"])

    def test_restart_reopens(self):
        out = json.loads(rb._format("click", {"ok": False, "error": "cloud_restarted"}))
        self.assertIn("reopens the page", out["guidance"])
        self.assertNotIn("end your turn", out["guidance"])

    def test_take_back_answers(self):
        out = json.loads(rb._format("take_back", {"ok": True, "runs_on": "cloud", "moved": True}))
        self.assertIn("back in the person's cloud browser", out["guidance"])
        out = json.loads(rb._format("take_back", {"ok": False, "error": "person_in_control"}))
        self.assertIn("do not take it from them", out["guidance"])
        out = json.loads(rb._format("take_back", {"ok": False, "error": "not_moved", "runs_on": "phone"}))
        self.assertIn("tap Done", out["guidance"])

    def test_take_back_ended_request(self):
        out = json.loads(rb._format("take_back", {"ok": False, "error": "not_moved", "runs_on": "phone", "handover_ended": True}))
        self.assertIn("next command reopens the page", out["guidance"])
        self.assertNotIn("tap Done", out["guidance"])

    def test_cloud_full_in_the_cloud_retries(self):
        out = json.loads(rb._format("click", {"ok": False, "error": "cloud_full", "runs_on": "cloud"}))
        self.assertIn("about a minute", out["guidance"])
        self.assertNotIn("end your turn", out["guidance"])

    def test_agent_take_back_injects_nothing(self):
        watch = {"id": "w-agent-1", "kind": "handover", "session_key": "s1", "end_view": {"auto": "agent", "runs_on": "cloud"}}
        with rb._watch_lock:
            rb._watches[watch["id"]] = watch
        injected = []
        saved, saved_save = rb._ctx, rb._save_watches
        rb._ctx = type("C", (), {"inject_message": staticmethod(lambda text, session_key=None: injected.append(text) or True)})()
        rb._save_watches = lambda: None
        try:
            rb._finish_watch(watch, "done")
        finally:
            rb._ctx, rb._save_watches = saved, saved_save
        self.assertEqual(injected, [])

    def test_tools(self):
        self.assertIn("client_browser_take_back", rb.SCHEMAS)
        self.assertIn(("client_browser_take_back", "take_back", "☁️"), rb._TOOLS)
        props = rb.SCHEMAS["client_browser_hand_over"]["parameters"]["properties"]
        self.assertIn("done_url", props)
        self.assertIn("I need the person", rb.SCHEMAS["client_browser_hand_over"]["description"])
        self.assertIn("client_browser_take_back", rb.browser_call_line())

    def test_watch_end_says_where(self):
        self.assertIn("gone back to their cloud browser", rb._where_after("done", {"runs_on": "cloud"}))
        self.assertIn("done_url", rb._where_after("done", {"runs_on": "cloud", "auto": "done_url"}))
        self.assertIn("stays on their phone", rb._where_after("declined", {"runs_on": "phone"}))
        self.assertEqual(rb._where_after("stopped", {"runs_on": "cloud"}), "")
        self.assertEqual(rb._where_after("done", {}), "")

if __name__ == "__main__":
    unittest.main()
