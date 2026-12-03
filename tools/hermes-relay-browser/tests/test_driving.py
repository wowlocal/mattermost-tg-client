"""The driving changes (docs/relay-agent-driving.md): the tap_at tool, and guidance that keeps hand-overs for what only
the person may do.

    python3 -m unittest discover -s tests -v
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import relay_browser  # noqa: E402


class DrivingTests(unittest.TestCase):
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
        self.assertIn("be sure the person asked for exactly that", g)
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
