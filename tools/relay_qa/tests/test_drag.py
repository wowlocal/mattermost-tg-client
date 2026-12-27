"""A coarse swipe must never count as a fine-step regression check."""
import os
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import device
import mojo_agent


class Drag(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.d = Mock(platform="ios")
        self.q = device.Q(self.d, temp.name, log=lambda _: None)

    def test_old_agent_ignoring_the_step_is_an_error(self):
        self.d.op.return_value = {"ok": True}
        with self.assertRaises(device.QAError):
            self.q.drag(50, 50, 140, 50, "fine", max_step=3, settle=0)

    @patch.object(mojo_agent, "axe")
    def test_fine_drag_sets_delta_on_the_device(self, axe):
        self.d.op.side_effect = lambda name, **kw: mojo_agent.handle(dict(kw, op=name, udid="test"))
        self.q.drag(50, 50, 140, 50, "fine", max_step=3, duration=0.6, settle=0)
        args = axe.call_args.args
        self.assertEqual(args[args.index("--delta") + 1], 3)
        self.assertEqual(args[args.index("--duration") + 1], 0.6)
        self.assertEqual(self.q.real_inputs, 1)

    @patch.object(mojo_agent, "axe")
    def test_default_swipe_keeps_its_sampling(self, axe):
        self.d.op.side_effect = lambda name, **kw: mojo_agent.handle(dict(kw, op=name, udid="test"))
        self.q.drag(50, 50, 140, 50, "ordinary", settle=0)
        self.assertNotIn("--delta", axe.call_args.args)
