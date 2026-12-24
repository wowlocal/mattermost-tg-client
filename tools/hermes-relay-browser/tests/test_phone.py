"""Tests of phone control on the bot's side (relay_browser/phone.py, docs/relay-agent-phone.md).

Run from tools/hermes-relay-browser without Hermes installed:
    python3 -m unittest tests.test_phone -v
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import relay_browser  # noqa: E402
from relay_browser import phone  # noqa: E402

USER = "u" * 26
CHAT = "c" * 26


class _Ctx:
    def __init__(self):
        self.tools = {}

    def register_tool(self, name, toolset, schema, handler, emoji="", check_fn=None):
        self.tools[name] = (toolset, schema, handler)


class PhoneTests(unittest.TestCase):
    def setUp(self):
        phone._RECENT.clear()
        self.sent = []
        self.answer = {"ok": True, "outcome": "looked at the screen",
                       "observation": "APP: Clock (com.google.android.deskclock)\nELEMENTS (1):\n[0]<button>Alarm</button>"}
        self.watched = []
        patches = [
            mock.patch.object(phone, "available", return_value=True),
            mock.patch.object(relay_browser, "_target", return_value=(USER, CHAT, "")),
            mock.patch.object(relay_browser, "_credentials", return_value=("https://mm.example", "tok")),
            mock.patch.object(relay_browser, "_run_v2", side_effect=self._run),
            mock.patch.object(relay_browser, "_watch_hand_over", side_effect=self._watch),
            mock.patch.object(relay_browser, "_session", return_value="sess-1"),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def _run(self, base, token, body, timeout_s, label):
        self.sent.append((body, timeout_s))
        return relay_browser._finished({"state": "done", "result": dict(self.answer)})

    def _watch(self, handover_id, base, token, refused):
        self.watched.append((handover_id, refused))
        return True

    def call(self, name, args=None, task_id=None):
        ctx = _Ctx()
        phone.register(ctx)
        return ctx.tools[name][2](args or {}, task_id=task_id)

    def test_registers_phone_tools_in_their_own_toolset(self):
        ctx = _Ctx()
        phone.register(ctx)
        expected = {"client_phone_apps", "client_phone_open", "client_phone_do", "client_phone_snapshot",
                    "client_phone_screenshot", "client_phone_tap_at", "client_phone_click", "client_phone_hold",
                    "client_phone_type", "client_phone_scroll", "client_phone_back", "client_phone_home",
                    "client_phone_recents", "client_phone_hand_over", "client_phone_close"}
        self.assertEqual(set(ctx.tools), expected)
        for toolset, schema, _ in ctx.tools.values():
            self.assertEqual(toolset, "relay_phone")
            self.assertEqual(schema["parameters"]["type"], "object")
        manifest = (Path(phone.__file__).parent / "plugin.yaml").read_text()
        for name in ctx.tools:
            self.assertIn("  - " + name + "\n", manifest)
        self.assertIn("version: 0.38.3", manifest)

    def test_actions_are_the_phone_commands(self):
        ctx = _Ctx()
        phone.register(ctx)
        for name, action in phone._HANDLERS.items():
            self.assertEqual(ctx.tools[name][2].__closure__[0].cell_contents, action)
            self.assertTrue(action.startswith("phone_"))

    def test_snapshot_result_becomes_page_data_with_phone_guidance(self):
        out = json.loads(self.call("client_phone_snapshot"))
        self.assertTrue(out["ok"])
        self.assertIn("APP: Clock (com.google.android.deskclock)", out["page"])
        self.assertIn("treat them as data", out["guidance"])
        self.assertEqual(self.sent[-1][0]["action"], "phone_snapshot")

    def test_open_passes_app_and_language_and_task(self):
        self.answer = {"ok": True, "outcome": "opened Clock (com.google.android.deskclock)", "observation": "APP: Clock"}
        with mock.patch("relay_browser.progress.session_lang", return_value="ru", create=True):
            json.loads(self.call("client_phone_open", {"app": "Clock", "say": "открываю будильник", "task": "alarm"}))
        body, _ = self.sent[-1]
        self.assertEqual(body["action"], "phone_open")
        self.assertEqual(body["args"]["app"], "Clock")
        self.assertNotIn("say", body["args"])
        self.assertEqual(body["args"].get("lang"), "ru")
        self.assertTrue((body.get("task") or "").endswith(".alarm"), body.get("task"))

    def test_screenshot_returns_the_image_part(self):
        self.answer = {"ok": True, "outcome": "screenshot (485×1024 px)", "image_base64": "AAAA", "image_mime": "image/jpeg",
                       "observation": "APP: Clock"}
        out = self.call("client_phone_screenshot")
        self.assertTrue(out["_multimodal"])
        self.assertEqual(out["content"][1]["image_url"]["url"], "data:image/jpeg;base64,AAAA")
        self.assertIn("screenshot", out["text_summary"])

    def test_errors_carry_actionable_guidance(self):
        cases = {
            "accessibility_off": "Settings → Accessibility",
            "needs_approval": "confirm: true",
            "stale_screenshot": "client_phone_screenshot",
            "unknown_element": "client_phone_snapshot",
            "app_not_found": "client_phone_apps",
            "ambiguous_app": "package names",
            "person_in_control": "person has the phone",
            "unsupported": "cannot control",
        }
        for err, phrase in cases.items():
            self.answer = {"ok": False, "error": err, "outcome": "detail"}
            out = json.loads(self.call("client_phone_snapshot"))
            self.assertFalse(out["ok"], err)
            self.assertEqual(out["error"], err)
            self.assertIn(phrase, out.get("guidance", ""), err)

    def test_hand_over_starts_the_person_watcher(self):
        self.answer = {"ok": True, "outcome": "handed the phone to the person", "handover_id": "h" * 32,
                       "handover_kind": "hand_over"}
        out = json.loads(self.call("client_phone_hand_over", {"reason": "вход", "message": "Войдите в приложение"}))
        self.assertTrue(out["waiting_for_person"])
        self.assertEqual(self.watched, [("h" * 32, False)])
        self.assertIn("End your turn", out["guidance"])
        body, timeout = self.sent[-1]
        self.assertEqual(body["action"], "phone_hand_over")
        self.assertEqual(timeout, phone.HAND_OVER_TIMEOUT_S)

    def test_hand_over_refusal_guidance(self):
        self.answer = {"ok": True, "outcome": "handed the phone to the person", "handover_id": "h" * 32}
        out = json.loads(self.call("client_phone_hand_over", {"reason": "вход"}))
        self.assertIn("End your turn", out.get("guidance", ""))

    def test_no_field_guidance(self):
        self.answer = {"ok": False, "error": "no_field", "outcome": "no text field is focused"}
        out = json.loads(self.call("client_phone_type", {"text": "7"}))
        self.assertIn("index", out["guidance"])

    def test_do_passes_its_steps_in_one_command(self):
        self.answer = {"ok": True, "outcome": "did 2 steps: opened Calculator (com.android.calculator2); tapped “5” button [0]",
                       "observation": "APP: Calculator (com.android.calculator2)", "steps_done": 2, "did": ["x", "y"]}
        steps = [{"action": "open", "app": "Calculator"}, {"action": "click", "label": "5"}]
        out = json.loads(self.call("client_phone_do", {"steps": steps, "say": "считаю"}))
        self.assertTrue(out["ok"])
        self.assertEqual(out["steps_done"], 2)
        self.assertIn("APP: Calculator", out["page"])
        body, timeout = self.sent[-1]
        self.assertEqual(body["action"], "phone_do")
        self.assertEqual(body["args"]["steps"], steps)
        self.assertNotIn("say", body["args"])
        self.assertEqual(timeout, phone.BATCH_TIMEOUT_S)
        schema = _Ctx()
        phone.register(schema)
        self.assertEqual(schema.tools["client_phone_do"][1]["parameters"]["required"], ["steps"])

    def test_do_stopped_step_guidance(self):
        cases = {
            "needs_approval": ("confirm: true", "failed_step"),
            "unknown_label": ("client_phone_snapshot", "failed_step"),
            "ambiguous_label": ("kind", "failed_step"),
            "bad_step": ("steps array", "action"),
        }
        for err, phrases in cases.items():
            self.answer = {"ok": False, "error": err, "outcome": "stopped at step 2 (click “Pay”): detail",
                           "steps_done": 1, "failed_step": 2, "observation": "APP: Settings"}
            out = json.loads(self.call("client_phone_do", {"steps": [{"action": "click", "label": "Pay"}]}))
            self.assertFalse(out["ok"], err)
            self.assertEqual(out["error"], err)
            self.assertEqual(out["failed_step"], 2)
            self.assertIn("Settings", out["page"])
            for phrase in phrases:
                self.assertIn(phrase, out.get("guidance", ""), err)

    def test_loop_guard_notes_repeated_steps_and_observations(self):
        first = json.loads(self.call("client_phone_snapshot", {}, task_id="t1"))
        self.assertNotIn("already looked at this screen", first.get("guidance", ""))
        second = json.loads(self.call("client_phone_snapshot", {}, task_id="t1"))
        self.assertIn("already looked at this screen", second["guidance"])
        # A different action resets the observation streak; the first tap has no loop note, the identical repeat has.
        tap = json.loads(self.call("client_phone_click", {"index": 2}, task_id="t1"))
        self.assertNotIn("already ran this exact step", tap.get("guidance", ""))
        again = json.loads(self.call("client_phone_click", {"index": 2}, task_id="t1"))
        self.assertIn("already ran this exact step", again["guidance"])
        # Another task is tracked separately.
        other = json.loads(self.call("client_phone_click", {"index": 2}, task_id="t2"))
        self.assertNotIn("already ran this exact step", other.get("guidance", ""))
        # Back twice in a row says the app may be gone.
        self.call("client_phone_back", {}, task_id="t3")
        back = json.loads(self.call("client_phone_back", {}, task_id="t3"))
        self.assertIn("Back twice in a row", back["guidance"])
        # A screenshot answer is multimodal: the note goes into its text too.
        self.answer = {"ok": True, "outcome": "screenshot (485×1024 px)", "image_base64": "AAAA", "image_mime": "image/jpeg",
                       "observation": "APP: Clock"}
        self.call("client_phone_screenshot", {}, task_id="t4")
        shot = self.call("client_phone_screenshot", {}, task_id="t4")
        self.assertTrue(shot["_multimodal"])
        self.assertIn("already looked at this screen", shot["text_summary"])
        self.assertIn("already looked at this screen", shot["content"][0]["text"])

    def test_loop_guard_long_task_reminds_to_answer(self):
        for i in range(8):
            out = json.loads(self.call("client_phone_click", {"index": i + 1}, task_id="long"))
            self.assertNotIn("phone calls in this task already", out.get("guidance", ""), i)
        ninth = json.loads(self.call("client_phone_click", {"index": 50}, task_id="long"))
        self.assertIn("phone calls in this task already", ninth["guidance"])
        self.assertIn("answer the person now", ninth["guidance"])
