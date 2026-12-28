"""python3 -m unittest discover -s tools/relay_qa/tests"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import lanes  # noqa: E402
from lanes import Queue  # noqa: E402


def lane(name, size="large", **kw):
    return dict({"name": name, "udid": name, "size": size, "kind": "ipad" if size == "ipad" else "phone",
                 "person": "p-" + name, "lang": "ru", "net": False}, **kw)


def meta(sid, **kw):
    return dict({"id": sid, "tags": [], "platforms": ["ios"]}, **kw)


OK = {"status": "pass", "duration": 1}
BAD = {"status": "fail", "error": "no «+»\ntrace", "duration": 1}


def simulate(q, seconds, fail=lambda job, lane: False):
    """Every lane works through the queue; returns (wall seconds, order of (lane, id))."""
    now, busy, order = 0.0, {}, []
    while True:
        for n in q.lanes:
            if n not in busy and n not in q.out:
                j = q.take(n)
                if j:
                    busy[n] = (now + seconds[j.id], j)
                    order.append((n, j.id))
        if not busy:
            return now, order
        n = min(busy, key=lambda k: busy[k][0])
        now, j = busy.pop(n)
        q.done(j, dict(BAD if fail(j, n) else OK))


class Placement(unittest.TestCase):
    def test_longest_first_and_balanced(self):
        secs = {"s%02d" % i: 10.0 + 7 * (i % 13) for i in range(60)}
        q = Queue([meta(s) for s in secs], [lane("a"), lane("b"), lane("c")], {k + "|phone": v for k, v in secs.items()})
        wall, order = simulate(q, secs)
        self.assertEqual(max(secs.values()), secs[order[0][1]])
        self.assertLess(wall, sum(secs.values()) / 3 + max(secs.values()))
        self.assertLess(wall, sum(secs.values()) / 3 * 1.05)
        self.assertEqual(60, len({s for _, s in order}))

    def test_phone_lanes_share_and_the_ipad_runs_its_own(self):
        ms = [meta("x"), meta("y", tags=["ipad"]), meta("z", run_on={"size": ["ipad"]})]
        q = Queue(ms, [lane("a"), lane("pad", "ipad")])
        self.assertEqual({("x", "phone"), ("y", "phone"), ("y", "ipad"), ("z", "ipad")}, {(j.id, j.kind) for j in q.jobs})
        every = Queue(ms, [lane("a"), lane("pad", "ipad")], ipad_all=True)
        self.assertIn(("x", "ipad"), {(j.id, j.kind) for j in every.jobs})

    def test_a_phone_scenario_in_an_ipad_only_run_is_left_out_on_purpose(self):
        q = Queue([meta("x"), meta("y", tags=["ipad"]), meta("z", run_on={"size": ["large"]})], [lane("pad", "ipad")])
        self.assertEqual((["x"], ["z"]), (q.left_out, [i for i, _ in q.unplaced]))

    def test_one_line_per_warning(self):
        vs = [{"id": i, "kind": "phone", "verdict": "pass", "why": "", "warnings": ["slow: %d s" % n]}
              for i, n in (("a", 6), ("b", 7))]
        self.assertEqual(1, lanes.summary(vs).count("WARNING"))

    def test_a_scenario_no_lane_can_run_is_reported(self):
        q = Queue([meta("n", needs=["net"]), meta("p", run_on={"person": ["dave"]})], [lane("a")])
        self.assertEqual([], q.jobs)
        v = {x["id"]: x for x in q.verdicts()}
        self.assertEqual({"not-run"}, {x["verdict"] for x in v.values()})
        self.assertIn("net_port", v["n"]["why"])
        self.assertFalse(lanes.all_clean(q.verdicts()))

    def test_the_only_able_lane_takes_its_own_work_first(self):
        q = Queue([meta("long"), meta("net", needs=["net"])], [lane("a"), lane("b", net=True)],
                  {"long|phone": 500, "net|phone": 5})
        self.assertEqual("net", q.take("b").id)
        self.assertEqual("long", q.take("a").id)

    def test_wants_net_goes_to_that_lane_while_it_lives(self):
        q = Queue([meta("score", wants=["net"])], [lane("a"), lane("b", net=True)])
        self.assertIsNone(q.take("a"))
        q.lane_out("b", "OCR is dead")
        self.assertEqual("score", q.take("a").id)


class Retry(unittest.TestCase):
    def test_on_another_lane_and_flaky(self):
        q = Queue([meta("x")], [lane("a"), lane("b")])
        q.done(q.take("a"), dict(BAD))
        self.assertIsNone(q.take("a"), "the lane it failed on waits for another one")
        q.done(q.take("b"), dict(OK))
        v = q.verdicts()[0]
        self.assertEqual("flaky", v["verdict"])
        self.assertEqual([("a", "fail"), ("b", "pass")], [(x["lane"], x["status"]) for x in v["attempts"]])
        self.assertIn("no «+»", lanes.summary([v]))
        self.assertFalse(lanes.all_clean([v]))

    def test_two_failures_is_a_failure_and_no_third_try(self):
        q = Queue([meta("x")], [lane("a"), lane("b"), lane("c")])
        q.done(q.take("a"), dict(BAD))
        q.done(q.take("b"), dict(BAD))
        self.assertIsNone(q.take("c"))
        self.assertEqual("fail", q.verdicts()[0]["verdict"])

    def test_same_lane_only_when_it_is_the_only_one(self):
        q = Queue([meta("x")], [lane("a")])
        q.done(q.take("a"), dict(BAD))
        q.done(q.take("a"), dict(OK))
        self.assertEqual("flaky", q.verdicts()[0]["verdict"])

    def test_an_error_counts_as_a_failure(self):
        q = Queue([meta("x")], [lane("a")])
        q.done(q.take("a"), {"status": "error", "error": "boom"})
        q.done(q.take("a"), {"status": "error", "error": "boom"})
        self.assertEqual("fail", q.verdicts()[0]["verdict"])

    def test_a_dead_lane_gives_its_job_back_and_is_not_a_result(self):
        q = Queue([meta("x")], [lane("a"), lane("b")])
        q.take("a")
        q.lane_out("a", "host gone")
        self.assertIsNone(q.take("a"))
        q.done(q.take("b"), dict(OK))
        self.assertEqual("pass", q.verdicts()[0]["verdict"])

    def test_a_failure_stays_when_every_other_lane_died(self):
        q = Queue([meta("x")], [lane("a"), lane("b")])
        q.done(q.take("a"), dict(BAD))
        q.lane_out("a", "prompt")
        q.lane_out("b", "prompt")
        self.assertEqual("fail", q.verdicts()[0]["verdict"])

    def test_nothing_ran(self):
        q = Queue([meta("x")], [lane("a")])
        q.lane_out("a", "prompt")
        self.assertEqual("not-run", q.verdicts()[0]["verdict"])
        self.assertFalse(lanes.all_clean([]))


class Parts(unittest.TestCase):
    def test_not_covered_is_not_a_pass(self):
        q = Queue([meta("score")], [lane("a")])
        q.done(q.take("a"), dict(OK, not_covered={"offline": "no net_port"}))
        v = q.verdicts()[0]
        self.assertEqual("partial", v["verdict"])
        self.assertIn("not covered: offline", lanes.summary([v]))
        self.assertFalse(lanes.all_clean([v]))

    def test_covered_by_another_passing_result_only(self):
        a = dict(OK, not_covered={"offline": "x"})
        self.assertEqual({}, lanes.uncovered([a, dict(OK, covered=["offline"])]))
        self.assertEqual({"offline": "x"}, lanes.uncovered([a, dict(BAD, covered=["offline"])]))


class Host(unittest.TestCase):
    L = dict(lanes.LIMITS)

    @staticmethod
    def host(**kw):
        return dict({"load": 1, "free": 76, "swap": 17.0, "swapout": 0.0, "booted": []}, **kw)

    def test_swap(self):
        busy = lambda starting, before=None, **kw: lanes.host_busy(self.host(**kw), self.L, starting, None, before)
        self.assertIsNone(busy(True), "17 GB of idle pages, nothing moving (Mojo, 2026-12-27)")
        self.assertIn("in use", busy(True, swap=20))
        self.assertIn("swapping out", busy(True, swapout=6))
        self.assertIsNone(busy(False, swapout=6))
        self.assertIn("swapping out", busy(False, swapout=25))
        self.assertIn("grew", busy(False, before=13.0))
        self.assertIsNone(busy(False, before=16.0))

    def test_limits(self):
        busy = lambda load, free, starting: lanes.host_busy(self.host(load=load, free=free), self.L, starting)
        self.assertIsNone(busy(9.9, 50, True))
        self.assertIn("load", busy(10, 50, True))
        self.assertIsNone(busy(15, 50, False), "its own lanes' load does not stop a run")
        self.assertIn("load", busy(24, 50, False))
        self.assertIn("memory", busy(1, 19, True))
        self.assertIsNotNone(lanes.host_busy({}, self.L, True), "unknown is busy")

    def test_simulators(self):
        lim = dict(self.L, sims=1)
        h = self.host(booted=["mine"])
        self.assertIsNone(lanes.host_busy(h, lim, True, udid="mine"))
        self.assertIn("simulator", lanes.host_busy(dict(h, booted=["theirs"]), lim, True, udid="mine"))


class Prompts(unittest.TestCase):
    def test_widget_location(self):
        seen = ["Чаты", "Разрешить виджетам", "из приложения «Relay»", "Запретить", "Разрешить"]
        self.assertEqual(("разрешить виджетам", "Разрешить"), lanes.os_prompt(seen))

    def test_unknown_is_left_to_a_person(self):
        self.assertEqual((" / ".join(["Не разрешать", "Разрешить"]), None),
                         lanes.os_prompt(["«Relay» запрашивает доступ к контактам", "Не разрешать", "Разрешить"]))

    def test_no_prompt(self):
        self.assertIsNone(lanes.os_prompt(["Чаты", "Разрешить", "Agent Browser"]))


class Durations(unittest.TestCase):
    def test_median_of_passes_by_kind(self):
        r = lambda s, d, name, model="iPhone Air": {"id": "x", "status": s, "duration": d, "device": {"name": name, "model": model}}
        out = lanes.durations([[r("pass", 10, "a"), r("pass", 30, "a")], [r("fail", 999, "a"), r("pass", 20, "a"),
                                                                           r("pass", 70, "p", "iPad Pro")]])
        self.assertEqual({"x|phone": 20, "x|ipad": 70}, out)


if __name__ == "__main__":
    unittest.main()
