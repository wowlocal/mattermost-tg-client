"""The dispatcher with lanes that are threads: no device, no agent."""
import multiprocessing
import os
import sys
import threading
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import fleet  # noqa: E402
import lanes  # noqa: E402
from test_lanes import lane, meta  # noqa: E402


class Proc:
    def __init__(self, target):
        self.t = threading.Thread(target=target, daemon=True)
        self.t.start()
        self.ended = False

    def join(self, timeout):
        self.t.join(0.2)

    def is_alive(self):
        return self.t.is_alive() and not self.ended

    def terminate(self):
        self.ended = True


def drive(q, names, behave, sha=lambda n: "b1", opens=lambda n: True):
    """`behave(lane, id)` -> (status, problems) or None: the lane dies. Returns (log, order)."""
    log, order = [], []

    def start(name):
        here, there = multiprocessing.Pipe()

        def body():
            if not opens(name):
                time.sleep(30)
                return
            there.send(("ready", {"commit": "c" * 40, "sha256": sha(name), "found": []}, []))
            while True:
                msg = there.recv()
                if msg[0] == "stop":
                    return
                order.append((name, msg[1]))
                r = behave(name, msg[1])
                if r is None:
                    there.close()
                    return
                there.send(("result", {"id": msg[1], "status": r[0], "error": "e" if r[0] != "pass" else "",
                                       "duration": 1}, r[1]))
        return here, Proc(body)
    fleet.run_queue(q, names, start, log.append)
    return log, order


class Dispatch(unittest.TestCase):
    def test_a_failed_health_repair_cannot_drop_the_original_failure(self):
        import health
        q = lanes.Queue([meta("x")], [lane("a"), lane("b")])
        job = q.take("a")
        result = {"status": "fail", "error": "value did not change"}
        with patch.object(health, "check", side_effect=TimeoutError()):
            problems = fleet.check_after(Mock(), result)
        q.done(job, result)
        q.lane_out("a", problems[0])
        q.done(q.take("b"), {"status": "pass"})
        verdict, = q.verdicts()
        self.assertEqual("flaky", verdict["verdict"])
        self.assertEqual("value did not change", verdict["attempts"][0]["error"])
        self.assertIn("TimeoutError", verdict["attempts"][0]["lane_problems"][0])

    def verdicts(self, q):
        return {v["id"]: v["verdict"] for v in q.verdicts()}

    def test_all_pass_each_once(self):
        q = lanes.Queue([meta("s%d" % i) for i in range(20)], [lane("a"), lane("b")])
        _, order = drive(q, ["a", "b"], lambda n, i: ("pass", []))
        self.assertEqual(20, len(order))
        self.assertTrue(lanes.all_clean(q.verdicts()))

    def test_a_flake_is_retried_on_the_other_lane(self):
        q = lanes.Queue([meta("x"), meta("y"), meta("z")], [lane("a"), lane("b")])
        first = []

        def behave(n, i):
            if i == "x" and not first:
                first.append(n)
                return "fail", []
            return "pass", []
        _, order = drive(q, ["a", "b"], behave)
        self.assertEqual({"x": "flaky", "y": "pass", "z": "pass"}, self.verdicts(q))
        self.assertEqual({"a", "b"}, {n for n, i in order if i == "x"})

    def test_a_lane_that_dies_loses_nothing(self):
        q = lanes.Queue([meta("s%d" % i) for i in range(6)], [lane("a"), lane("b")])
        log, order = drive(q, ["a", "b"], lambda n, i: None if n == "a" else ("pass", []))
        self.assertTrue(lanes.all_clean(q.verdicts()))
        self.assertTrue([l for l in log if l.startswith("LANE OUT a")])

    def test_an_unhealthy_lane_gets_no_more_work_and_its_failure_stays(self):
        q = lanes.Queue([meta("s%d" % i) for i in range(6)], [lane("a"), lane("b")])
        _, order = drive(q, ["a", "b"], lambda n, i: ("fail", ["iOS asks"]) if n == "a" else ("pass", []))
        self.assertEqual(1, len([1 for n, _ in order if n == "a"]))
        self.assertEqual(1, list(self.verdicts(q).values()).count("flaky"))

    def test_every_lane_out_ends_and_says_what_did_not_run(self):
        q = lanes.Queue([meta("x"), meta("y")], [lane("a")])
        drive(q, ["a"], lambda n, i: ("fail", ["OCR is dead"]))
        self.assertEqual(["fail", "not-run"], sorted(self.verdicts(q).values()))

    def test_another_build_is_refused(self):
        q = lanes.Queue([meta("x"), meta("y")], [lane("a"), lane("b")])

        def behave(n, i):
            time.sleep(0.3)
            return "pass", []
        log, order = drive(q, ["a", "b"], behave, sha=lambda n: "b-" + n)
        self.assertEqual({"a"}, {n for n, _ in order})
        self.assertTrue([l for l in log if "another build" in l])

    def test_a_lane_that_never_opens_does_not_hold_the_run(self):
        q = lanes.Queue([meta("x")], [lane("a"), lane("b")])
        t = time.time()
        drive(q, ["a", "b"], lambda n, i: ("pass", []), opens=lambda n: n == "a")
        self.assertLess(time.time() - t, 10)
        self.assertTrue(lanes.all_clean(q.verdicts()))


if __name__ == "__main__":
    unittest.main()
