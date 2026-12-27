"""Replays must reach the broken state, even on a different test account."""
import os
import sys
import unittest
from unittest.mock import Mock, call, patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import qa
import seed


def scenario(name):
    return qa.load_scenario(os.path.join(qa.SCENARIOS, name + ".py"))[0]


class Replay(unittest.TestCase):
    def test_submenu_back_is_a_row_not_a_chat_preview(self):
        back = scenario("hub/card_menu_is_telegram").back_label
        for label in ("Back", "‹ Back", "< Назад", "+ Назад"):
            self.assertTrue(back(label), label)
        for label in ("backlog", "go back", "час назад", "Back to work"):
            self.assertFalse(back(label), label)

    def test_drawer_uses_interactive_widgets_in_display_order(self):
        order = scenario("hub/drawer_interactive_first_tap").order
        drawer = {"topWidgets": ["widget:drawer-cart-3-10/dns-cart", "widget:drawer-pulse-4/status"],
                  "moreWidgets": ["widget:drawer-tap-counter-1/count", "widget:drawer-pulse-4/streak",
                                  "widget:drawer-mac-status-2/summary", "widget:drawer-pulse-9/streak",
                                  "widget:drawer-tap-counter-6/count"]}
        cart = drawer["topWidgets"][0]
        self.assertEqual(order(drawer).index(cart), 0)
        drawer["moreWidgets"].append(drawer["topWidgets"].pop(0))
        self.assertEqual(order(drawer).index(cart), 4)

    def test_scripted_turn_refuses_other_people(self):
        for config in ({"person": "qa-demo"}, {"person": "someone", "scripted_dm": True}):
            s = seed.Seeder("test", config)
            s._use_bot = Mock()
            self.assertRaises(seed.SeedError, s.op_scripted_turn, True)
            s._use_bot.assert_not_called()

    @patch.object(seed.time, "sleep", lambda _: None)
    def test_scripted_reply_target(self):
        s = seed.Seeder("test", {"person": "qa-demo", "scripted_dm": True})
        s._use_bot = Mock()
        s._target = ("fixture", "dm")
        s.op_person_post = Mock(return_value={"id": "root"})
        s.op_bot_post = Mock()
        for threaded in (True, False):
            self.assertEqual(s.op_scripted_turn(threaded)["channel"], "dm")
            self.assertEqual(s.op_person_post.call_args.kwargs["channel"], "dm")
            self.assertEqual(s.op_bot_post.call_args.kwargs["root_id"], "root" if threaded else None)

    def test_failed_forum_check_restores_auto_only_for_the_fixture_bot(self):
        mod = scenario("chat/flat_bot_not_forum")
        q = Mock()
        q.seeder.cfg = {"scripted_dm": True}
        q.seed.return_value = {"channel": "dm"}
        history = {"override": "auto", "bots": {}, "forums": [{"channel": "dm"}]}
        with patch.object(mod, "forum_state", return_value=history), patch.object(mod.time, "sleep"):
            with self.assertRaisesRegex(AssertionError, "New Chat"):
                with mod.former_forum(q):
                    raise AssertionError("New Chat")
        self.assertEqual(q.setup.call_args_list, [call("bot-topics", bot="agent-browser", mode="off"),
                                                  call("bot-topics", bot="agent-browser", mode="auto")])

    def test_unflagged_lane_never_scripts_either_side(self):
        mod = scenario("chat/flat_bot_not_forum")
        q = Mock()
        q.seeder.cfg = {}
        with mod.former_forum(q):
            pass
        q.seed.assert_not_called()
        q.setup.assert_not_called()
