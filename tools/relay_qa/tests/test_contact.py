"""Lease, orientation and delivery rules for the optional phone input helper."""
import os
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import mojo_agent as agent


class Contact(unittest.TestCase):
    def setUp(self):
        screen = dict(type="Application", x=0, y=0, w=402, h=874)
        self.tap = dict(op="tap", udid="a", x=90, y=100, hold=0.12)
        self.tree = Mock(return_value=[screen])
        self.helper = Mock()
        self.clock = Mock(return_value=100)
        for context in (
                patch.dict(agent._leases, {"a": ("qa", 130)}, clear=True),
                patch.dict(agent._contacts, {}, clear=True),
                patch.object(agent.os, "access", return_value=True),
                patch.object(agent.time, "time", self.clock),
                patch.object(agent, "has_serve", return_value=True),
                patch.object(agent, "tree", self.tree),
                patch.object(agent, "Contact", self.helper)):
            context.start()
            self.addCleanup(context.stop)

    def test_one_connection_per_lease_and_one_request_per_gesture(self):
        reply = agent.handle(self.tap)
        self.assertEqual("idb", reply["input_route"])
        agent.handle(dict(op="lease", udid="a", owner="qa", ttl=900))
        agent.handle(dict(self.tap, hold=1.4))
        self.helper.assert_called_once_with("a")
        connection = self.helper.return_value
        self.assertEqual(2, connection.send.call_count)
        self.assertEqual(2, self.tree.call_count)
        command = connection.send.call_args.args[0]
        self.assertEqual([[90, 100]], command["points"])
        self.assertEqual(1.4, command["hold"])
        self.assertIsNone(command["step"])
        agent.handle(dict(op="release", udid="a", owner="other"))
        connection.close.assert_not_called()
        agent.handle(dict(op="release", udid="a", owner="qa"))
        connection.close.assert_called_once()
        self.assertFalse(agent._contacts)

    def test_expired_or_missing_lease_cannot_use_helper(self):
        self.assertIsNone(agent.phone_contact("b", self.tap))
        self.clock.return_value = 130
        self.assertIsNone(agent.phone_contact("a", self.tap))
        self.helper.assert_not_called()

    def test_recheck_the_lease_after_starting(self):
        self.clock.side_effect = [120, 132]
        with self.assertRaisesRegex(RuntimeError, "lease expired"):
            agent.handle(self.tap)
        self.helper.return_value.send.assert_not_called()
        self.helper.return_value.close.assert_called_once()

    def test_same_driver_carries_the_correct_step_and_burst(self):
        swipe = dict(op="swipe", udid="a", x1=2, y1=400, x2=230, y2=395, duration=0.6)
        agent.handle(swipe)
        reply = agent.handle(dict(swipe, max_step=3))
        self.assertEqual(3, reply["max_step"])
        agent.handle(dict(op="taps", udid="a", points=[[120, 20]] * 3, hold=0.06, gap=0.15))
        first, second, third = [call.args[0] for call in self.helper.return_value.send.call_args_list]
        self.assertEqual((50, 3), (first["step"], second["step"]))
        self.assertEqual([[2, 400], [230, 395]], second["points"])
        self.assertEqual((3, 0.06, 0.15), (len(third["points"]), third["hold"], third["gap"]))

    def test_no_retry_or_change_of_driver_on_ambiguous_input(self):
        self.helper.return_value.send.side_effect = TimeoutError()
        with patch.object(agent, "hid") as hid, patch.object(agent, "axe") as axe:
            with self.assertRaises(TimeoutError):
                agent.handle(self.tap)
            hid.assert_not_called()
            axe.assert_not_called()
        self.helper.return_value.send.assert_called_once()
        self.helper.return_value.close.assert_called_once()
        self.assertFalse(agent._contacts)

    def test_landscape_split_and_missing_frames_do_not_use_portrait_coordinates(self):
        for tree in ([], [dict(type="Application", w=874, h=402, x=0, y=0)],
                     [dict(type="Application", w=834, h=1194, x=0, y=0)],
                     [dict(type="Application", w=402, h=874, x=127, y=0)]):
            self.tree.return_value = tree
            self.assertIsNone(agent.phone_contact("a", self.tap))
        self.helper.assert_not_called()

    def test_no_binary_means_no_extra_read(self):
        agent.os.access.return_value = False
        self.assertIsNone(agent.phone_contact("a", self.tap))
        self.tree.assert_not_called()
