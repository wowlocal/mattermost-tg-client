"""The driving changes (docs/relay-agent-driving.md): the tap_at tool, and guidance that keeps hand-overs for what only
the person may do.

    python3 -m unittest discover -s tests -v
"""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import relay_browser  # noqa: E402


class DrivingTests(unittest.TestCase):
    def test_structured_observation_reaches_the_model_and_progress_labels(self):
        from relay_browser.progress import page_labels

        structured = {"version": 1, "title": "Shop", "elements": [
            {"index": 0, "label": "В корзину", "context": {"title": "Молоко 1 л", "text": "Молоко 1 л 95 ₽"}},
        ]}
        payload = relay_browser._format("click", {"observation": "legacy text", "observation_data": structured})
        self.assertEqual(json.loads(payload)["page"], structured)
        self.assertNotIn("legacy text", payload)
        self.assertEqual(page_labels(payload), ({0: "В корзину"}, "Shop"))
        legacy = relay_browser._format("click", {"observation": "legacy text"})
        self.assertEqual(json.loads(legacy)["page"], "legacy text")

    def test_tap_at_is_a_tool(self):
        schema = relay_browser.SCHEMAS["client_browser_tap_at"]
        self.assertEqual(schema["parameters"]["required"], ["x", "y"])
        self.assertIn(("client_browser_tap_at", "tap_at", "🎯"), relay_browser._TOOLS)
        text = (Path(relay_browser.__file__).parent / "plugin.yaml").read_text()
        self.assertIn("  - client_browser_tap_at\n", text)
        for needle in ("stale_screenshot", "not_reachable", "nothing_there", "pixels of that image"):
            self.assertIn(needle, schema["description"])

    def test_type_keeps_its_index(self):
        # A field reached with tap_at gets an index; there is no typing into "whatever has the focus".
        self.assertEqual(relay_browser.SCHEMAS["client_browser_type"]["parameters"]["required"], ["index", "text"])

    def test_hand_over_only_for_the_person(self):
        g = relay_browser.GUIDANCE
        self.assertIn("A missing [N] is not a reason to hand the page over, unless tap_at answers not_reachable", g)
        self.assertIn("Hand over only what only the person should do", g)
        # The brakes (docs/relay-browser-v2.md, 2.4): a consequential step is confirmed on the page, checkout included.
        self.assertIn("call client_browser_confirm and end your turn", g)
        self.assertIn("also when they asked you to buy", g)
        self.assertNotIn("A popup or overlay you cannot get past: ask the person to take over", g)
        desc = relay_browser.SCHEMAS["client_browser_hand_over"]["description"]
        self.assertIn("Not for a button or field without an [index]", desc)
        self.assertNotIn("or a popup you cannot get past", desc)

    def test_skill_says_the_same(self):
        skill = (Path(relay_browser.__file__).resolve().parents[1] / "skills" / "relay" / "SKILL.md").read_text()
        for needle in ("client_browser_tap_at", "Hand over for it only if", "SCROLL AREAS", "Brakes"):
            self.assertIn(needle, skill)


if __name__ == "__main__":
    unittest.main()


class TapAtSupportTests(unittest.TestCase):
    """Relay apps before tap_at answer unknown_action and advertise no tap_at feature (the review's item 5)."""

    def test_unknown_action_on_an_older_app_says_to_hand_over(self):
        result = {"ok": False, "error": "unknown_action", "detail": "unknown action tap_at", "client_features": ["tasks"]}
        relay_browser._note_tap_at_support("tap_at", result)
        self.assertEqual(result["error"], "tap_at_unsupported")
        self.assertIn("hand the page over for this step", result["detail"])

    def test_a_screenshot_from_an_app_without_tap_at_says_so(self):
        older = {"ok": True, "client_features": ["tasks"]}
        relay_browser._note_tap_at_support("screenshot", older)
        self.assertIn("cannot tap at a point", older["tap_at_note"])
        newer = {"ok": True, "client_features": ["tasks", "tap_at"]}
        relay_browser._note_tap_at_support("screenshot", newer)
        self.assertNotIn("tap_at_note", newer)
        unknown = {"ok": True}
        relay_browser._note_tap_at_support("screenshot", unknown)
        self.assertNotIn("tap_at_note", unknown)

    def test_other_errors_are_left_alone(self):
        result = {"ok": False, "error": "stale_screenshot", "detail": "moved"}
        relay_browser._note_tap_at_support("tap_at", result)
        self.assertEqual(result["error"], "stale_screenshot")
        self.assertIn("tap_at_unsupported", relay_browser.SCHEMAS["client_browser_tap_at"]["description"])


class CookieGuidanceTests(unittest.TestCase):
    def test_cookies_are_declined_never_accepted(self):
        g = relay_browser.GUIDANCE
        self.assertIn("for cookies choose Reject, Decline or Necessary only, or close it, never Accept all", g)
        skill = (Path(relay_browser.__file__).resolve().parents[1] / "skills" / "relay" / "SKILL.md").read_text()
        self.assertIn("never Accept\n  all", skill)

    def test_skill_steps_are_in_order(self):
        import re
        skill = (Path(relay_browser.__file__).resolve().parents[1] / "skills" / "relay" / "SKILL.md").read_text()
        section = skill.split("## 2. Driving their browser", 1)[1].split("### Handing over", 1)[0]
        numbers = [int(n) for n in re.findall(r"^(\d+)\. \*\*", section, re.M)]
        self.assertEqual(numbers, list(range(1, len(numbers) + 1)))
