"""Screen layout and OCR cases seen during successive Home Screen scenarios."""
import os
import sys
import unittest
from unittest.mock import Mock, call, patch

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "scenarios", "home-widgets"))
import device
import _hw_common as home


def element(label, x, y=135, w=20, h=14, kind="StaticText", identifier=""):
    return device.El(dict(label=label, x=x, y=y, w=w, h=h, type=kind, id=identifier))


class Scoreboard(unittest.TestCase):
    def setUp(self):
        self.q = Mock()
        self.widget = element("Relay", 24, 88, 354, 191)
        self.us = element("Мы", 109)
        self.them = element("Они", 268)
        self.bad = [element("I9W", 109), self.them]

    def test_read_missing_side_by_column(self):
        self.q.d.texts_in.return_value = [self.us]
        self.assertEqual([self.us, self.them], home.score_names(self.q, self.widget, self.bad))
        self.q.d.texts_in.assert_called_once_with(24, 126, 177, 70)

    def test_repeated_right_name_is_not_a_left_name(self):
        self.q.d.texts_in.return_value = []
        self.assertEqual([self.them], home.score_names(self.q, self.widget, [self.them, self.them]))

    def test_score_must_actually_be_present_under_each_name(self):
        self.q.d.texts_in.side_effect = [self.bad, [self.us], self.bad, [self.us]]
        left, right = element("0", 111, 160), element("0", 270, 160)
        self.q.widget_probe.side_effect = [[right, element("0", 272, 160)], [right, left, right, left]]
        self.assertNotEqual((0, 0), home.scores(self.q, self.widget))
        self.assertEqual((0, 0), home.scores(self.q, self.widget))
        self.q.widget_elements.assert_not_called()

    def test_probe_both_sets_of_real_controls(self):
        self.q.d.texts_in.side_effect = [self.bad, [self.us]]
        self.q.widget_probe.return_value = [element("+", 142, 200, kind="Button", identifier="relay-home-score-plus-0")]
        buttons = home.controls(self.q, self.widget)
        points = self.q.widget_probe.call_args.args[1]
        self.assertTrue(any(x < self.widget.cx for x, _ in points))
        self.assertTrue(any(x > self.widget.cx for x, _ in points))
        self.assertEqual(["relay-home-score-plus-0"], [e.id for e in buttons])

    def test_home_pages_cleaned_before_their_icons_can_flow_back(self):
        with patch.object(home, "to_page") as visit, patch.object(home, "page", return_value=(1, 3)), \
                patch.object(home, "widgets", return_value=[]), patch.object(home, "unjiggle"):
            home.remove_all(self.q)
        self.assertEqual(visit.call_args_list, [call(self.q, 1)] +
                         [call(self.q, n, exact=True) for n in (3, 2, 1)])
