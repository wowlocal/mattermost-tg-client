"""Replays must reach the broken state, even on a different test account."""
import json
import os
import sys
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, call, patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import qa
import seed


def scenario(name):
    return qa.load_scenario(os.path.join(qa.SCENARIOS, name + ".py"))[0]


class Replay(unittest.TestCase):
    def test_widget_checks_near_the_deadline_without_turning_grace_into_a_pass(self):
        helper = scenario("home-widgets/_bot_updates")
        for elapsed, seconds in ((0, 3), (55, 20), (117, 1), (1610, 20), (1790, 1), (1899, 1), (1901, 0)):
            self.assertEqual(seconds, helper.next_poll(elapsed, helper.REAL_WAIT))
        self.assertEqual(1, helper.next_poll(52, helper.SHORT_WAIT))
        for first in (1799.6, 1800.0, 1810.0):
            q = Mock()
            now = [0.0]
            def read(*args, **kw):
                now[0] = first
                return [SimpleNamespace(label="67%")]
            with patch.object(helper, "to_page"), patch.object(helper, "widget_at"), \
                    patch.object(helper, "widget_text", side_effect=read), \
                    patch.object(helper, "widget_sees", side_effect=lambda *a, **k: now.__setitem__(0, first + 2)), \
                    patch.object(helper.time, "monotonic", lambda: now[0]):
                self.assertEqual(first, helper.wait_widget(q, "67%", 0, helper.REAL_WAIT, "background"))
            self.assertEqual(first > 1800, q.not_covered.called)
            self.assertEqual(first <= 1800, q.covered.called)

    def test_widget_foreground_measurement_includes_all_time_from_update_to_visible(self):
        helper = scenario("home-widgets/_bot_updates")
        for elapsed in (4.85, 5.0, 5.12):
            with self.subTest(elapsed=elapsed):
                q = Mock()
                q.check.side_effect = lambda value, message: self.assertTrue(value, message)
                now = [0.0]
                q.launch.side_effect = lambda: now.__setitem__(0, 18)
                q.seed.side_effect = lambda *a, **k: now.__setitem__(0, 18.2)
                def observe(*args, **kw):
                    now[0] = 18 + elapsed
                with patch.object(helper, "widget_at", return_value="medium"), \
                        patch.object(helper.time, "monotonic", lambda: now[0]), \
                        patch.object(helper.time, "sleep", lambda t: now.__setitem__(0, now[0] + t)), \
                        patch.object(helper, "widget_sees", side_effect=observe) as read:
                    if elapsed <= 5:
                        helper.foreground_update(q)
                        self.assertEqual(2, read.call_count)
                        self.assertEqual(0, read.call_args_list[1].kwargs["index"])
                    else:
                        with self.assertRaisesRegex(AssertionError, "within 5 s"):
                            helper.foreground_update(q)
                    self.assertAlmostEqual(2.2, read.call_args_list[0].kwargs["timeout"])
                    self.assertEqual("medium", read.call_args_list[0].kwargs["w"])
                    q.home.assert_called_once()

    def test_drawer_requires_four_distinct_tiles_on_one_screen(self):
        slide = scenario("hub/drawer_tiles_live")
        q = Mock()
        q.check.side_effect = lambda value, message: self.assertTrue(value, message)
        fewer = {"a", "b", "c"}
        with patch.object(slide.time, "sleep"), patch.object(slide, "visible_fixtures") as visible:
            visible.side_effect = [fewer, {"d", "e", "f"}, fewer, fewer, fewer]
            with self.assertRaisesRegex(AssertionError, "fewer than four"):
                slide.run(q)
            visible.side_effect = [fewer, {"a", "b", "c", "d"}]
            slide.run(q)

    def test_drawer_cannot_scroll_past_a_stale_tile(self):
        drawer = scenario("hub/drawer_tiles_live")
        q = Mock()
        q.check.side_effect = lambda value, message: self.assertTrue(value, message)
        q.setup.return_value = {"extra": {"drawer": {"tiles": [
            {"key": "widget:drawer-reading-list-8/list", "live": False},
            {"key": "widget:unrelated", "live": True}]}}}
        with patch.object(drawer.time, "sleep"), patch.object(drawer.time, "time", side_effect=[0, 20]):
            with self.assertRaisesRegex(AssertionError, "still show a picture"):
                drawer.run(q)
        self.assertEqual(q.swipe.call_args_list, [call("up", distance=0.35)] * 3)

    def test_auto_night_toast_settles_before_finding_the_otter(self):
        case = scenario("agent-control/toast_above_bar")
        q = Mock()
        steps = []
        with patch.object(case, "hold"), patch.object(case, "to_root"), patch.object(case, "close_bar_if_any"), \
                patch.object(case, "ui", return_value={"toast": True}), patch.object(case, "setting", return_value=False), \
                patch.object(case.time, "sleep", side_effect=steps.append), patch.object(case, "open_sheet", side_effect=StopIteration):
            with self.assertRaises(StopIteration):
                case.run(q)
        self.assertEqual(steps, [6.5])

    def test_watch_uses_the_specific_visible_task(self):
        helper = scenario("browser/otter_clear_of_browser_bars").watch_task
        q = Mock()
        q.check.side_effect = lambda value, message: self.assertTrue(value, message)
        other = SimpleNamespace(id="relay-start-task-open-bot/previous")
        target = SimpleNamespace(id="relay-start-task-open-bot/qa-otter-bars")
        q.wait_for.return_value = [other, target]
        helper(q, "qa-otter-bars")
        q.wait_for.assert_called_once_with(id="relay-start-task-open-*", timeout=20)
        q.tap.assert_called_once_with(id=target.id)
        q.tap.reset_mock()
        q.wait_for.return_value = [other]
        with self.assertRaises(AssertionError):
            helper(q, "qa-otter-bars")
        q.tap.assert_not_called()

    def test_slide_window_includes_a_stationary_blank_until_the_page_arrives(self):
        slide = scenario("browser/bar_swipe_direct_slide")
        samples = [(0.0, 0, 52, False), (0.1, 7, 45, False), (0.2, 40, 31, True),
                   (0.8, 40, 31, True), (0.9, 52, 0, False)]
        self.assertEqual(slide.switch_window(samples), (0.1, 0.8, [0.2, 0.8]))
        self.assertEqual(slide.switch_window([(0.0, 0, 0, False)]), (None, None, []))

    def test_slide_checks_the_actual_last_frame_before_passing(self):
        slide = scenario("browser/bar_swipe_direct_slide")
        q = Mock(screen_w=402, screen_h=874)
        q.check.side_effect = lambda value, message: self.assertTrue(value, message)
        frames = [(i / slide.FPS, str(i)) for i in range(31)]
        q.record.return_value = frames
        samples = [(t, 25 if i >= 9 else 0, 29 if i <= 16 else 0, False)
                   for i, (t, _) in enumerate(frames)]
        with patch.object(slide, "two_tabs"), patch.object(slide, "own_tabs"), patch.object(slide, "open_tabs"), \
                patch.object(slide, "measure_pages", return_value=samples):
            q.frame_texts.return_value = []
            with self.assertRaisesRegex(AssertionError, "last recorded frame"):
                slide.run(q)
            q.frame_texts.side_effect = lambda path: [SimpleNamespace(label="MSI RTX 5070", cy=300)] if path == "30" else []
            slide.run(q)
            samples[12] = (12 / slide.FPS, 25, 29, True)
            with self.assertRaisesRegex(AssertionError, "blank in 1"):
                slide.run(q)
            samples[12] = (12 / slide.FPS, 25, 29, False)
            q.record.return_value = frames[:20]
            with self.assertRaisesRegex(AssertionError, "settled page"):
                slide.run(q)

    def test_hub_pull_starts_below_the_folder_tabs(self):
        helper = scenario("hub/card_menu_is_telegram").open_band
        for width, x in ((402, 0.5), (1032, 0.18)):
            q = Mock(screen_w=width)
            q.wait_for.side_effect = [[], [], [], ["card"]]
            helper(q)
            self.assertEqual(q.swipe.call_args_list, [call("down", at=(x, 0.4), distance=0.48)] * 2)
            q.see.assert_called_once_with(id="relay-hub-card-*", timeout=8)

    def test_identical_static_fixture_is_posted_again_without_editing_it(self):
        s = seed.Seeder("test", {"person": "qa-demo"})
        s._use_bot = Mock()
        templates, widgets = Mock(), Mock()
        templates.relay_widget_template.return_value = json.dumps(dict(ok=True, post_id="old", already_posted=True))
        templates.build.return_value = dict(ok=True, html="calculator", caption="card", public_data={"value": 4})
        widgets.relay_widget_post.return_value = {"text_summary": json.dumps(dict(ok=True, post_id="fresh"))}
        plugin = SimpleNamespace(widget_templates=templates, widgets=widgets)
        with patch.dict(sys.modules, {"relay_browser": plugin}):
            self.assertEqual("fresh", s.op_widget_template("calculator", {}, "card")["post_id"])
            widgets.relay_widget_post.assert_called_once_with(dict(html="calculator", caption="card",
                                                                    public_data={"value": 4}, snapshot=False,
                                                                    _report=False))
            widgets.relay_widget_post.return_value = {"ok": True, "post_id": "old"}
            self.assertRaises(seed.SeedError, s.op_widget_template, "calculator", {}, "card")

    def test_new_fixture_is_only_posted_once(self):
        s = seed.Seeder("test", {"person": "qa-demo"})
        s._use_bot = Mock()
        templates, widgets = Mock(), Mock()
        templates.relay_widget_template.return_value = json.dumps(dict(ok=True, post_id="fresh"))
        with patch.dict(sys.modules, {"relay_browser": SimpleNamespace(widget_templates=templates, widgets=widgets)}):
            self.assertEqual("fresh", s.op_widget_template("calculator", {}, "card")["post_id"])
            widgets.relay_widget_post.assert_not_called()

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
