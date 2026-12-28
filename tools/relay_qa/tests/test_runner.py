"""The parts of qa.py and device.py that need no device."""
import os
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import device  # noqa: E402
import gate  # noqa: E402
import lanes  # noqa: E402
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


class Strips(unittest.TestCase):
    def test_cover_the_screen_with_an_overlap(self):
        self.assertEqual([0.0, 240.0, 480.0, 720.0], device.strip_tops(874, 300.0, 60.0))
        self.assertEqual([0.0], device.strip_tops(250, 300.0, 60.0))

    def test_a_line_at_an_inner_edge_is_left_to_the_next_strip(self):
        t = lambda y, h=10: device.El({"y": y, "h": h})
        got = device.inside_strip([t(241), t(250), t(532)], 240, 540, 874)
        self.assertEqual([250], [x.y for x in got])
        self.assertEqual(1, len(device.inside_strip([t(1)], 0, 300, 874)), "the screen's own top edge cuts nothing")
        self.assertEqual(1, len(device.inside_strip([t(860, 14)], 720, 874, 874)))


class Pace(unittest.TestCase):
    def test_explicit_focus_wait_is_preserved_even_if_the_last_observation_is_paid(self):
        now = [100.0]
        c = device.Clock(2)
        with patch.object(device.time, "time", lambda: now[0]), \
                patch.object(device, "_sleep", lambda t: now.__setitem__(0, now[0] + t)):
            c.slept(1.2)
            c.pay(settle_only=True)
            self.assertAlmostEqual(101.2, now[0])
            c.owe(0.8)
            c.slept(1.2)
            c.pay(settle_only=True)
            self.assertAlmostEqual(103.2, now[0])
            c.pay()
            self.assertAlmostEqual(105.2, now[0])

    def test_idb_keys_wait_for_settle_and_look_keeps_the_whole_window(self):
        now = [100.0]
        d = device.Device("test")
        d._exchange = Mock(side_effect=[dict(ok=True, input_route="idb"), dict(ok=True),
                                       dict(ok=True, elements=[])])
        with patch.object(device.time, "time", lambda: now[0]), \
                patch.object(device, "_sleep", lambda t: now.__setitem__(0, now[0] + t)):
            d.op("tap", x=1, y=2)
            d.clock.owe(0.8)
            d.op("key", name="return")
            self.assertAlmostEqual(100.8, now[0])
            d.clock.owe(0.5)
            d.elements()
            self.assertAlmostEqual(103.3, now[0])

    def test_read_only_server_check_cannot_clear_a_pending_observation(self):
        q = q_with(Seeder(0))
        q.d.clock = device.Clock(2)
        q.d.clock.fast_input = True
        now = [100.0]
        with patch.object(device.time, "time", lambda: now[0]), \
                patch.object(device, "_sleep", lambda t: now.__setitem__(0, now[0] + t)):
            q.d.clock.owe(1.0)
            now[0] = 102
            q.seed("home_person_list")
            q.d.clock.pay()
            self.assertEqual(103, now[0])
            q.seed("home_update")
            q.d.clock.pay()
            self.assertEqual(105, now[0])

    def test_motion_records_the_whole_settle_after_finger_up(self):
        q = q_with(Seeder(0))
        q.d.clock = device.Clock(2.0)
        q.screen = Mock()
        events = []

        def capture(op, **kw):
            events.append(op)
            if op == "record_stop":
                raise StopIteration()  # no video to decode in this unit test

        q.d.op = capture
        with patch.object(device.time, "time", return_value=100), patch.object(device, "_sleep", side_effect=events.append):
            with self.assertRaises(StopIteration):
                q.record("test", lambda: q._settle(2.0))
        self.assertEqual(["record_start", 2.0, "record_stop"], events)

    def test_a_failed_action_still_stops_the_recording(self):
        q = q_with(Seeder(0))
        q.screen = Mock()
        q.d.op = Mock()
        with self.assertRaisesRegex(device.QAError, "lost input"):
            q.record("test", Mock(side_effect=device.QAError("lost input")))
        q.d.op.assert_called_with("record_stop", timeout=120)

    def test_two_empty_frames_cannot_satisfy_last_match(self):
        q = q_with(Seeder(0))
        q.d.clock.owe(5)
        q._before = []
        e = device.El(dict(label="Open", value="", id="", type="Button", x=1, y=2, w=44, h=44))
        q.screen_w = q.screen_h = 400
        with patch.object(q, "_read", side_effect=[[], [], [e], [e]]), patch.object(device, "_sleep"):
            found, early = q._wait_to_tap("Open", -1, 5)
        self.assertTrue(early)
        self.assertEqual([e], found)

    def test_missing_last_match_reports_qa_failure(self):
        q = q_with(Seeder(0))
        with patch.object(q, "_wait_to_tap", return_value=([], False)), patch.object(q, "_save"):
            with self.assertRaisesRegex(device.QAError, "no element"):
                q.tap("Open", index=-1)

    def test_scenario_sleep_adds_once_to_the_remaining_settle(self):
        for delay, seconds in ((0, 3), (2, 1), (2, 5)):
            with self.subTest(delay=delay, seconds=seconds):
                q = q_with(Seeder(0))
                now = [100.0]

                def advance(t):
                    now[0] += t

                with patch.object(device.time, "time", lambda: now[0]), patch.object(device, "_sleep", advance):
                    q.d.clock.owe(delay)
                    qa.scenario_sleep(q, advance, seconds)
                    self.assertEqual(100 + seconds, now[0])
                    q.d.clock.pay()
                    self.assertEqual(100 + delay + seconds, now[0])


class Guard(unittest.TestCase):
    CALM = {"load": 2, "free": 70, "swap": 5, "swapout": 0, "booted": []}

    def test_health_launch_waits_for_home_after_fast_input(self):
        import health
        import json

        now = [100.0]
        events = []
        d = device.Device("test")
        d.clock.fast_input = True

        def exchange(body, timeout):
            events.append((json.loads(body)["op"], now[0]))
            return {"ok": True}

        def advance(seconds):
            now[0] += seconds

        d._exchange = exchange
        with patch.object(device.time, "time", lambda: now[0]), patch.object(device, "_sleep", advance), \
                patch.object(health.time, "sleep", advance), patch.object(health, "ocr_problem", return_value=None), \
                patch.object(health, "look", return_value=([], None)):
            self.assertEqual(([], []), health.check(d, {}, "test"))
        self.assertEqual([("button", 100), ("launch", 102)], events)
        self.assertEqual(106, now[0])

    def test_only_a_refused_connection_means_no_shared_listener(self):
        private = Mock(agent="http://127.0.0.1:1111")
        for error in (TimeoutError(), ConnectionResetError(), device.QAError("busy")):
            with patch.object(qa, "Device") as shared:
                shared.return_value.op.side_effect = error
                with self.assertRaises(type(error)):
                    qa.lease_device(private, "qa")
                private.op.assert_not_called()
                shared.return_value.close.assert_called_once()
        with patch.object(qa, "Device") as shared:
            shared.return_value.op.side_effect = ConnectionRefusedError()
            qa.lease_device(private, "qa")
        private.op.assert_called_once_with("lease", owner="qa")

    def test_shared_lease_is_returned_when_the_private_one_is_refused(self):
        private = Mock(agent="http://127.0.0.1:1111")
        private.op.side_effect = device.QAError("busy")
        with patch.object(qa, "Device") as shared:
            with self.assertRaises(device.QAError):
                qa.lease_device(private, "qa")
            shared.return_value.op.assert_called_with("release", owner="qa")

    def test_private_lease_is_returned_even_when_shared_release_times_out(self):
        private = Mock(agent="http://127.0.0.1:1111")
        with patch.object(qa, "Device") as shared:
            shared.return_value.op.side_effect = TimeoutError()
            with self.assertRaises(TimeoutError):
                qa.lease_device(private, "qa", "release")
        private.op.assert_called_once_with("release", owner="qa")

    def test_broken_connect_does_not_leave_a_dead_socket_or_replay_input(self):
        d = device.Device("test")
        with patch.object(device.http.client, "HTTPConnection") as make:
            make.return_value.connect.side_effect = TimeoutError()
            with self.assertRaises(TimeoutError):
                d.op("tap", x=1, y=2)
            self.assertIsNone(d._conn)
            make.return_value.connect.assert_called_once()
            make.return_value.request.assert_not_called()

    def test_lane_holds_lease_when_checking_installed_build(self):
        lane = qa.Lane({"device": "rc3-full"}, "run", "")
        with patch.object(qa, "lease_device") as lease, patch.object(lane, "installed") as installed:
            installed.side_effect = lambda: self.assertTrue(lane.leased)
            with self.assertRaises(qa.BuildChanged):
                lane.open()
            lease.assert_called_with(lane.d, lane.owner, "release")
            self.assertFalse(lane.leased)

    def test_waits_until_calm(self):
        now = [0.0]
        d = FakeDevice([dict(self.CALM, load=40), dict(self.CALM, swapout=90), self.CALM])
        waited = qa.wait_for_host(d, True, log=lambda s: None, sleep=lambda s: now.__setitem__(0, now[0] + s),
                                  clock=lambda: now[0])
        self.assertEqual(30, waited)

    def test_a_booted_device_still_needs_a_quiet_host_at_start(self):
        lane = qa.Lane({"device": "rc3-full"}, "run", "")
        udid = lane.dc["udid"]
        lane.d = Mock()
        lane.d.op.side_effect = [dict(self.CALM, booted=[udid]), {"booted": True}]
        with patch.object(qa, "wait_for_host", return_value=7.0) as wait:
            lane.boot()
        wait.assert_called_once_with(lane.d, True, udid, lane.log)
        self.assertEqual(7, lane.host_waited)

    def test_long_widget_wait_renews_as_it_polls_then_releases(self):
        lane = qa.Lane({"device": "rc3-full"}, "run", "")
        with patch.object(qa, "lease_device") as lease, patch.object(lane.d, "_exchange", return_value={"ok": True}):
            lane.lease()
            lane.d.op("look")
            self.assertEqual(lease.call_count, 1)
            lane.renew_at = 0
            lane.d.op("look")
            lane.d.op("look")
            self.assertEqual(lease.call_count, 2)
            lane.close()
            lease.assert_called_with(lane.d, lane.owner, "release")
            self.assertIsNone(lane.d.renew_lease)

    def test_install_refuses_a_held_lane_before_boot(self):
        with patch.object(qa, "Lane") as cls:
            lane = cls.return_value
            lane.lease.side_effect = device.QAError("busy")
            with self.assertRaises(device.QAError):
                qa.install_on_lane("phone", "app.ipa", "rev", False)
            lane.boot.assert_not_called()
            lane.d.op.assert_not_called()
            lane.close.assert_called_once()

    def test_registration_failure_fails_the_install_and_releases(self):
        with patch.object(qa, "Lane") as cls, patch.object(qa, "mojo_sh", return_value=4):
            lane = cls.return_value
            lane.dc = {"udid": "test"}
            with self.assertRaises(device.QAError):
                qa.install_on_lane("phone", "app.ipa", "rev", False)
            lane.d.op.assert_called_once_with("install", ipa="app.ipa", commit="rev", keep_data=True, timeout=900)
            lane.close.assert_called_once()

    def test_gives_up_and_never_goes_ahead(self):
        now = [0.0]
        d = FakeDevice([dict(self.CALM, load=40)])
        self.assertRaises(qa.HostBusy, qa.wait_for_host, d, True, log=lambda s: None,
                          sleep=lambda s: now.__setitem__(0, now[0] + 600), clock=lambda: now[0])


class Parts(unittest.TestCase):
    def test_ipad_plan_includes_split_view_and_widget_bounds(self):
        chosen = [m for _, m in qa.select([], "area:home-widgets,regression")]
        pad = dict(name="test", kind="ipad", size="ipad", lang="ru", net=True)
        planned = {j.id for j in lanes.Queue(chosen, [pad]).jobs}
        self.assertTrue({"browser/tab-close-one", "chat/risen-chat-visible",
                         "home-widgets/language-size", "home-widgets/picker"} <= planned)
        self.assertNotIn("browser/bar-swipe-direct-slide", planned)
        self.assertNotIn("home-widgets/bot-updates-real", planned)

    def test_setup_is_not_part_of_an_area_or_all(self):
        for names, suite in (([], "all"), (["widgets"], ""), ([], "area:widgets")):
            ids = {m["id"] for _, m in qa.select(names, suite)}
            self.assertIn("widgets/card-drags", ids)
            self.assertNotIn("widgets/lane-dave-in", ids)
            self.assertNotIn("widgets/lane-dave-out", ids)
            self.assertFalse(any(i.startswith("tmp/") for i in ids))
        self.assertEqual(1, len(qa.select(["widgets/lane-dave-in"], "")))

    def test_only_a_release_or_explicit_run_gets_the_long_timeline(self):
        def ids(names, suite):
            return {m["id"] for _, m in qa.select(names, suite)}
        real = "home-widgets/bot-updates-real"
        self.assertNotIn(real, ids([], "smoke,regression,area:home-widgets"))
        self.assertNotIn(real, ids(["home-widgets"], ""))
        self.assertIn("home-widgets/bot-updates", ids([], "area:home-widgets"))
        self.assertIn(real, ids([], "release"))
        self.assertIn(real, ids([], "all"))
        self.assertIn(real, ids([real], ""))

    def test_widget_timings_follow_the_wait_policy_across_the_split(self):
        names = ["home-widgets/bot-updates", "home-widgets/bot-updates-real"]
        metas = [m for _, m in qa.select(names, "")]
        phone = dict(name="test", kind="phone", size="large")
        previous = dict(id=names[0], status="pass", duration=4319)
        history = lanes.durations([[previous]])
        plan = lanes.Queue(metas, [phone], history)
        self.assertEqual([840, 4319], [j.seconds for j in plan.jobs])
        short = dict(previous, timing_id=metas[0]["timing_id"], duration=759)
        updated = lanes.Queue(metas, [phone], lanes.durations([[previous, short]]))
        self.assertEqual([759, 4319], [j.seconds for j in updated.jobs])
        self.assertEqual(names[1], updated.take("test").id)

    def test_net(self):
        self.assertFalse(q_with(Seeder(0)).can("net"))
        self.assertTrue(q_with(Seeder(0, {"net_port": 1})).can("net"))

    def test_needs_are_read_from_the_scenario(self):
        metas = {m["id"]: m for _, m in qa.select([], "all")}
        self.assertEqual(["net"], metas["hub/remove-offline"]["needs"])
        self.assertEqual([], metas["home-widgets/scoreboard"]["needs"])
        self.assertEqual(["net"], metas["home-widgets/scoreboard"]["wants"])


class WarmStart(unittest.TestCase):
    def test_only_opted_in_phone_runs(self):
        meta = dict(id="sample", start_at_chats=True, tags=["smoke"])
        phone = dict(size="small")
        with patch.dict(os.environ, RELAY_QA_COLD_START="0"):
            self.assertTrue(qa.can_reset(meta, phone))
            for overrides in (dict(relaunch=False), dict(start_at_chats=False), dict(seed=["step"]),
                              dict(launch_args=["a"]), dict(tags=["lane-setup"])):
                self.assertFalse(qa.can_reset(dict(meta, **overrides), phone))
            self.assertFalse(qa.can_reset(meta, dict(size="ipad")))
            self.assertFalse(qa.can_reset(meta, dict(phone, platform="android")))
        with patch.dict(os.environ, RELAY_QA_COLD_START="1"):
            self.assertFalse(qa.can_reset(meta, phone))

    def test_reset_requires_clean_state_and_no_modal(self):
        q = Mock()
        state = dict(selectedTab="chats", drawer={"phase": "closed"}, launcher={"menuUp": False}, card={"up": False})
        q.setup.return_value = dict(ok=True, extra=state)
        q.screen.return_value = [Mock(id="relay-tabbar-accessory")]
        self.assertTrue(qa.reset_to_chats(q))
        q.setup.assert_called_once_with("nav", do="tab", name="chats")
        for key in state:
            q.setup.return_value = dict(ok=True, extra={k: v for k, v in state.items() if k != key})
            self.assertFalse(qa.reset_to_chats(q))
        q.setup.return_value = dict(ok=True, extra=state)
        for ids in ([], ["relay-tabbar-accessory", "relay-agent-sheet"],
                    ["relay-browser-address"], ["relay-tabbar-accessory", "inputView"]):
            q.screen.return_value = [Mock(id=i) for i in ids]
            self.assertFalse(qa.reset_to_chats(q))

    def test_retries_and_failures_force_a_fresh_launch(self):
        lane = qa.Lane({"device": "rc3-full"}, "run", "evidence")
        lane.inst = dict(commit="x", sha256="build")
        with patch.object(qa, "wait_for_host", return_value=0), patch.object(lane, "lease"), \
                patch.object(qa, "can_reset", return_value=True), patch.object(lane, "installed", return_value=lane.inst), \
                patch.object(qa, "run_one", side_effect=[dict(status=v) for v in ("pass", "pass", "pass", "fail", "pass")]) as run:
            for name in ("first", "second", "retry-on-this-lane", "other", "after-failure"):
                lane.run(None, {"id": name}, retry=name.startswith("retry"))
        self.assertEqual([False, True, False, True, False], [c.kwargs["reuse"] for c in run.call_args_list])


class Evidence(unittest.TestCase):
    def test_motion_frames_stay_with_their_own_variant(self):
        # Two lanes share a scenario directory. A shorter second clip must neither
        # overwrite the first clip's frames nor inherit its tail.
        def decode(args, timeout):
            with open(args[args.index("-i") + 1], "rb") as f:
                clip = f.read()
            for i, byte in enumerate(clip, 1):
                with open(args[-1] % i, "wb") as f:
                    f.write(bytes([byte]))

        with tempfile.TemporaryDirectory() as out, patch.object(device.subprocess, "check_call", side_effect=decode):
            clips = []
            for lane, encoded in (("one", "YWJj"), ("two", "ZA==")):
                q = device.Q(FakeDevice(), out, {"device": lane}, log=lambda s: None)
                q.screen = Mock()
                q.d.op = Mock(side_effect=[{}, {"mp4": encoded}])
                clips.append(q.record("swipe", lambda: None))
            self.assertEqual([3, 1], [len(clip) for clip in clips])
            for clip, expected in zip(clips, (b"abc", b"d")):
                for (_, path), byte in zip(clip, expected):
                    with open(path, "rb") as f:
                        self.assertEqual(bytes([byte]), f.read())

    def test_a_missing_capture_cannot_give_a_clean_queue_verdict(self):
        with tempfile.TemporaryDirectory() as out:
            path = os.path.join(out, "sample.png")
            for kind in ("no receipt", "lost transfer", "no tree", "complete"):
                with self.subTest(kind=kind):
                    if kind in ("no tree", "complete"):
                        with open(path, "wb") as f:
                            f.write(b"picture")
                    if kind == "complete":
                        with open(os.path.join(out, "sample.tree.json"), "w") as f:
                            f.write("[]")
                    shot = dict(state="after", path=path, sha256="" if kind == "no receipt" else "present")
                    r = dict(id="sample", status="pass", real_inputs=1, assertions=1, shots=[shot])
                    q = lanes.Queue([dict(id="sample")], [dict(name="lane", kind="phone")])
                    q.done(q.take("lane"), r)
                    qa.check_pictures([r])
                    self.assertEqual("pass" if kind == "complete" else "partial", q.verdicts()[0]["verdict"])
                    self.assertEqual(kind == "complete", not gate.parts_missing({"sample": [r]}))

    def test_device_input_error_saves_the_screen_once_without_repeating_the_action(self):
        import types
        for by_device in (True, False):
            def action(q):
                if by_device:
                    raise device.QAError("inputFailed")
                q.fail("missing button")

            d = FakeDevice()
            d.op = Mock(side_effect=[{}, {"crashes": []}])
            mod = types.SimpleNamespace(run=Mock(side_effect=action))
            meta = dict(id="sample", file="sample.py", sha256="test", flows=[], tags=[], bugs=[])
            with tempfile.TemporaryDirectory() as out, patch.object(device.Q, "launch"), \
                    patch.object(device.Q, "_save", return_value="fail-1.png") as save, patch.object(qa.time, "sleep"), \
                    patch.object(device.Q, "log"):
                result = qa.run_one(mod, meta, d, {}, out)
            mod.run.assert_called_once()
            save.assert_called_once_with("fail-1")
            self.assertEqual("fail", result["status"])
            self.assertEqual("inputFailed" if by_device else "missing button", result["error"])
            self.assertEqual("fail-1.png", result["failure_picture"])

    def test_a_missing_crash_check_is_visible_and_cannot_pass(self):
        def action(q):
            q.real_inputs = q.assertions = 1

        d = FakeDevice()
        d.op = Mock(side_effect=[{}, TimeoutError()])
        mod = Mock()
        mod.run.side_effect = action
        meta = dict(id="sample", file="sample.py", sha256="test", flows=[], tags=[], bugs=[])
        with tempfile.TemporaryDirectory() as out, patch.object(device.Q, "launch"), \
                patch.object(qa.time, "sleep"), patch.object(device.Q, "log"):
            result = qa.run_one(mod, meta, d, {}, out)
        self.assertEqual("error", result["status"])
        self.assertIn("could not check for crashes", result["warnings"][0])

    def test_passing_retry_cannot_clear_failure_until_next_run(self):
        failed = dict(id="x", status="fail", _run="1", variant={"device": "a"})
        passed = dict(failed, status="pass", real_inputs=1, assertions=1, retried=True)
        first = gate.latest_by_scenario([failed, passed])
        self.assertFalse(gate.good(next(iter(first.values()))))
        clean = dict(passed, _run="2", retried=False)
        latest = gate.latest_by_scenario([failed, passed, clean])
        self.assertTrue(gate.good(next(iter(latest.values()))))

    def test_same_lane_retry_uses_its_own_shots(self):
        lane = qa.Lane({"device": "rc3-full"}, "run", "evidence")
        lane.inst = dict(commit="x", sha256="build")
        with patch.object(qa, "wait_for_host", return_value=0), patch.object(lane, "lease"), \
                patch.object(lane, "installed", return_value=lane.inst), patch.object(qa, "run_one", return_value={}) as run:
            for _ in range(2):
                lane.run(None, {"id": "area/case"})
        paths = [call.args[4] for call in run.call_args_list]
        self.assertEqual(["evidence/shots/area/case", "evidence/shots/area/case/attempt-2"], paths)

    def test_cloud_unavailable_never_sends_a_command_or_passes(self):
        mod, meta = qa.select(["cloud-first/start-in-cloud"], "")[0]
        q = q_with(Seeder(0))
        q.seed = Mock(return_value=dict(active=False, available=False, allowed=False, enabled=False, reachable=False))
        with self.assertRaises(device.NotRunnable):
            mod.run(q)
        q.seed.assert_called_once_with("cloud_status")
        job = lanes.Job(meta, "phone", 1)
        job.attempts = [dict(lane="a", status="not-run", error="no dev cloud")]
        self.assertEqual("not-run", lanes.verdict(job)["verdict"])
        self.assertFalse(lanes.all_clean([lanes.verdict(job)]))
        self.assertFalse(gate.good(job.attempts[0]))

    def test_an_offered_but_broken_cloud_is_a_failure(self):
        mod, _ = qa.select(["cloud-first/start-in-cloud"], "")[0]
        q = q_with(Seeder(0))
        q.seed = Mock(return_value=dict(active=False, available=True, allowed=True, enabled=True, reachable=False))
        with self.assertRaises(device.QAError) as error:
            mod.run(q)
        self.assertNotIsInstance(error.exception, device.NotRunnable)
        self.assertIn("ENVIRONMENT", str(error.exception))


if __name__ == "__main__":
    unittest.main()
