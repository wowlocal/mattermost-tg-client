"""The parts of qa.py and device.py that need no device."""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import device  # noqa: E402
import qa  # noqa: E402


class FakeDevice:
    platform = "ios"

    def __init__(self, hosts=()):
        self.clock = device.Clock(0.0)
        self.hosts = list(hosts)

    def op(self, name, **kw):
        return self.hosts.pop(0) if len(self.hosts) > 1 else self.hosts[0]


class Seeder:
    def __init__(self, refuse, cfg=None):
        self.refuse, self.cfg = refuse, cfg or {}

    def op(self, op, **kw):
        if self.refuse:
            self.refuse -= 1
            raise AssertionError("HTTP 409 the person has no Relay client online")
        return {"ok": True}


def q_with(seeder):
    q = device.Q(FakeDevice(), tempfile.mkdtemp(), {}, log=lambda s: None)
    q.seeder = seeder
    q._launched_at = device.time.time()
    return q


class SlowConnection(unittest.TestCase):
    def setUp(self):
        self.sleep, device._sleep = device._sleep, lambda s: None

    def tearDown(self):
        device._sleep = self.sleep

    def test_a_refusal_is_a_warning_in_the_result(self):
        q = q_with(Seeder(2))
        q._seed_online("ui", {})
        self.assertEqual(1, len(q.warnings))
        self.assertIn("slow connection", q.warnings[0])

    def test_no_refusal_no_warning(self):
        q = q_with(Seeder(0))
        q._seed_online("ui", {})
        self.assertEqual([], q.warnings)

    def test_later_than_30_s_fails(self):
        q = q_with(Seeder(1))
        q._launched_at -= 31
        self.assertRaises(AssertionError, q._seed_online, "ui", {})


class Guard(unittest.TestCase):
    CALM = {"load": 2, "free": 70, "swap": 5, "swapout": 0, "booted": []}

    def test_waits_until_calm(self):
        now = [0.0]
        d = FakeDevice([dict(self.CALM, load=40), dict(self.CALM, swapout=90), self.CALM])
        waited = qa.wait_for_host(d, True, log=lambda s: None, sleep=lambda s: now.__setitem__(0, now[0] + s),
                                  clock=lambda: now[0])
        self.assertEqual(30, waited)

    def test_gives_up_and_never_goes_ahead(self):
        now = [0.0]
        d = FakeDevice([dict(self.CALM, load=40)])
        self.assertRaises(qa.HostBusy, qa.wait_for_host, d, True, log=lambda s: None,
                          sleep=lambda s: now.__setitem__(0, now[0] + 600), clock=lambda: now[0])


class Parts(unittest.TestCase):
    def test_net(self):
        self.assertFalse(q_with(Seeder(0)).can("net"))
        self.assertTrue(q_with(Seeder(0, {"net_port": 1})).can("net"))

    def test_needs_are_read_from_the_scenario(self):
        metas = {m["id"]: m for _, m in qa.select([], "all")}
        self.assertEqual(["net"], metas["hub/remove-offline"]["needs"])
        self.assertEqual([], metas["home-widgets/scoreboard"]["needs"])
        self.assertEqual(["net"], metas["home-widgets/scoreboard"]["wants"])


if __name__ == "__main__":
    unittest.main()
