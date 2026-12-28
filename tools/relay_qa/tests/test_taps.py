"""Tap transport changes apply to the next gesture only."""
import json
import os
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import device


class TapRoute(unittest.TestCase):
    def setUp(self):
        self.sent = []
        self.now = 0.0
        self.elapsed = 0.3
        self.reply = {"ok": True}
        clock = patch.object(device.time, "monotonic", lambda: self.now)
        clock.start()
        self.addCleanup(clock.stop)

    def make(self, mode="auto", platform="ios"):
        with patch.dict(os.environ, RELAY_QA_TAP_MODE=mode):
            d = device.Device("test", platform)
        d._exchange = self.exchange
        d.clock = device.Clock(0.0)
        d.on_input = Mock()
        return d

    def exchange(self, body, timeout):
        self.sent.append(json.loads(body))
        self.now += self.elapsed
        return self.reply

    def tap(self, d, seconds=0.3, hold=0.12):
        self.elapsed = seconds
        d.op("tap", x=1.5, y=2, hold=hold)

    def test_two_slow_responses_switch_only_the_next_short_press(self):
        d = self.make()
        for seconds in (6, 0.3, 5, 6, 1):
            self.tap(d, seconds)
        self.assertEqual(["tap"] * 4 + ["taps"], [r["op"] for r in self.sent])
        self.assertEqual(dict(udid="test", op="taps", points=[[1.5, 2]], hold=0.12), self.sent[-1])
        self.assertEqual(5, d.on_input.call_count)
        d.on_input.assert_called_with("tap")
        self.tap(self.make())
        self.assertEqual("tap", self.sent[-1]["op"])

    def test_ambiguous_press_fails_and_is_never_replayed(self):
        d = self.make()
        self.reply = {"ok": False, "error": "inputFailed"}
        with self.assertRaisesRegex(device.QAError, "inputFailed"):
            self.tap(d)
        self.assertEqual(1, len(self.sent))
        self.reply = {"ok": True}
        d.op("tap", x=100, y=200)
        self.assertEqual([[100, 200]], self.sent[1]["points"])

    def test_hold_time_does_not_count_as_latency(self):
        d = self.make()
        for _ in range(2):
            self.tap(d, 3.2, 3)
        self.tap(d)
        self.assertEqual(["tap"] * 3, [r["op"] for r in self.sent])

    def test_never_convert_long_presses_swipes_bursts_or_android(self):
        d = self.make("batch")
        self.tap(d, hold=0.8)
        d.op("swipe", x1=1, y1=2, x2=3, y2=4, max_step=3)
        d.op("taps", points=[[1, 2], [3, 4]], gap=0.1)
        self.tap(self.make("batch", "android"))
        self.assertEqual(["tap", "swipe", "taps", "tap"], [r["op"] for r in self.sent])
        self.assertEqual(3, self.sent[1]["max_step"])
        self.assertEqual(2, len(self.sent[2]["points"]))

    def test_single_mode_never_switches(self):
        d = self.make("single")
        for _ in range(3):
            self.tap(d, 5)
        self.assertEqual(["tap"] * 3, [r["op"] for r in self.sent])
